defmodule GrappaWeb.UserSettingsControllerTest do
  @moduledoc """
  REST surface for `Grappa.UserSettings` — push notifications cluster
  B3 (2026-05-14).

  First exposed accessor: `notification_prefs`. Two endpoints:
    * `GET /me/settings/notification-prefs` — falls back to defaults.
    * `PUT /me/settings/notification-prefs` — validates + persists.

  Coverage:
    * Auth gating: 401 without bearer; visitor returns 200 (V4 lift —
      previously 403 user-only).
    * GET happy path: defaults shape when never persisted.
    * GET reflects last PUT.
    * PUT happy path: 200 + persisted, normalized whitelist.
    * PUT validation: no-trigger-enabled rejected with 422 + field_errors.
    * PUT body shapes: bare prefs map AND wrapped under `notification_prefs`.
    * PUT preserves other settings keys (highlight_patterns interop).
    * Visitor parity (V4): GET + PUT both succeed; settings persist
      against the `{:visitor, uuid}` subject.
  """
  use GrappaWeb.ConnCase, async: true

  import Grappa.{AuthFixtures, UserSettingsFixtures}

  alias Grappa.UserSettings

  defp default_prefs_wire do
    %{
      "channel_messages_all" => false,
      "channel_messages_only" => [],
      "channel_mentions" => true,
      "private_messages_all" => true,
      "private_messages_only" => [],
      "presence_online" => false,
      "presence_offline" => false,
      # #866 — nothing muted by default; the wire carries the key so a client
      # can tell "no mutes" from "a server that predates the field".
      "muted_targets" => %{},
      # #1480 — the in-app beep preset, shipped SILENT. Same reasoning as the
      # line above for why the key is on the wire at all, and the value is the
      # ruling: an untouched subject makes no sound.
      "notification_sound" => "none"
    }
  end

  defp valid_prefs_wire(overrides \\ %{}) do
    Map.merge(default_prefs_wire(), overrides)
  end

  describe "GET /me/settings/notification-prefs — auth gating" do
    test "401 without bearer", %{conn: conn} do
      conn = get(conn, "/me/settings/notification-prefs")
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 for a visitor subject — visitor-parity V4", %{conn: conn} do
      {_, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> get("/me/settings/notification-prefs")

      assert %{"notification_prefs" => prefs} = json_response(conn, 200)
      assert prefs == default_prefs_wire()
    end
  end

  describe "GET /me/settings/notification-prefs — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "returns defaults when user has never persisted prefs", %{conn: conn} do
      conn = get(conn, "/me/settings/notification-prefs")

      assert %{"notification_prefs" => prefs} = json_response(conn, 200)
      assert prefs == default_prefs_wire()
    end

    test "reflects the most-recent PUT", %{conn: conn, user: user} do
      {:ok, _} =
        UserSettings.put_notification_prefs({:user, user.id}, %{
          channel_messages_all: false,
          channel_messages_only: ["#sbiffo"],
          channel_mentions: true,
          private_messages_all: false,
          private_messages_only: ["alice"],
          presence_online: false,
          presence_offline: false
        })

      conn = get(conn, "/me/settings/notification-prefs")

      assert %{"notification_prefs" => prefs} = json_response(conn, 200)

      assert prefs == %{
               "channel_messages_all" => false,
               "channel_messages_only" => ["#sbiffo"],
               "channel_mentions" => true,
               "private_messages_all" => false,
               "private_messages_only" => ["alice"],
               "presence_online" => false,
               "presence_offline" => false,
               "muted_targets" => %{},
               # #1480 — the PUT above is a pre-#1480 body: it names every key
               # the old client knew and NOT the sound. The endpoint is a full
               # replace, so this asserts the one place absence must not mean
               # "reset" — the reader still answers with the default rather
               # than dropping the key.
               "notification_sound" => "none"
             }
    end
  end

  describe "PUT /me/settings/notification-prefs — auth gating" do
    test "401 without bearer", %{conn: conn} do
      conn = put(conn, "/me/settings/notification-prefs", valid_prefs_wire())
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 + persisted for a visitor subject — visitor-parity V4", %{conn: conn} do
      {visitor, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/notification-prefs", valid_prefs_wire(%{"channel_messages_only" => ["#vis"]}))

      assert %{"notification_prefs" => returned} = json_response(conn, 200)
      assert returned["channel_messages_only"] == ["#vis"]

      stored = UserSettings.get_notification_prefs({:visitor, visitor.id})
      assert stored.channel_messages_only == ["#vis"]
    end
  end

  describe "PUT /me/settings/notification-prefs — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "200 + persisted prefs (bare body shape)", %{conn: conn, user: user} do
      body = valid_prefs_wire(%{"channel_messages_only" => ["#sbiffo"]})
      conn = put(conn, "/me/settings/notification-prefs", body)

      assert %{"notification_prefs" => returned} = json_response(conn, 200)
      assert returned["channel_messages_only"] == ["#sbiffo"]

      stored = UserSettings.get_notification_prefs({:user, user.id})
      assert stored.channel_messages_only == ["#sbiffo"]
    end

    test "lowercases + trims whitelist members on PUT", %{conn: conn, user: user} do
      body =
        valid_prefs_wire(%{
          "channel_messages_only" => ["  #SBIFFO ", "#Italia"],
          "private_messages_only" => ["Alice"]
        })

      conn = put(conn, "/me/settings/notification-prefs", body)

      assert %{"notification_prefs" => returned} = json_response(conn, 200)
      assert returned["channel_messages_only"] == ["#sbiffo", "#italia"]
      assert returned["private_messages_only"] == ["alice"]

      stored = UserSettings.get_notification_prefs({:user, user.id})
      assert stored.channel_messages_only == ["#sbiffo", "#italia"]
    end

    # #866 — the nested mute map has to survive the wire in BOTH directions.
    # Everything else in this envelope is a flat boolean or a list of strings;
    # this is the first key whose value is an object, so the atom-vs-string
    # round-trip through the `:map` column has one more level to get wrong.
    test "round-trips the nested muted_targets map, folded", %{conn: conn, user: user} do
      # #1038 — the key is the composite `"<slug> <folded target>"`: the SLUG
      # rides through verbatim and only the TARGET half folds.
      body = valid_prefs_wire(%{"muted_targets" => %{"azzurra #NOISY" => %{"until" => nil}}})
      conn = put(conn, "/me/settings/notification-prefs", body)

      assert %{"notification_prefs" => returned} = json_response(conn, 200)
      assert returned["muted_targets"] == %{"azzurra #noisy" => %{"until" => nil}}

      stored = UserSettings.get_notification_prefs({:user, user.id})
      assert stored.muted_targets == %{"azzurra #noisy" => %{"until" => nil}}
    end

    # #1038 — the bare-key posture, asserted at the HTTP boundary where an old
    # cic bundle actually meets it. The unit test in `user_settings_test.exs`
    # covers the same rule; this one proves the REQUEST still succeeds, which
    # is the half that matters to a client too old to know about the new key.
    test "drops a bare mute key but still answers 200 and keeps the rest", %{
      conn: conn,
      user: user
    } do
      body =
        valid_prefs_wire(%{
          "muted_targets" => %{
            "#from-an-old-bundle" => %{"until" => nil},
            "azzurra #keepme" => %{"until" => nil}
          }
        })

      conn = put(conn, "/me/settings/notification-prefs", body)

      assert %{"notification_prefs" => returned} = json_response(conn, 200)
      assert returned["muted_targets"] == %{"azzurra #keepme" => %{"until" => nil}}

      stored = UserSettings.get_notification_prefs({:user, user.id})
      assert stored.muted_targets == %{"azzurra #keepme" => %{"until" => nil}}
    end
  end

  describe "PUT /me/settings/notification-prefs — validation" do
    setup %{conn: conn} do
      {_, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id)}
    end

    test "422 when no trigger is enabled", %{conn: conn} do
      body =
        valid_prefs_wire(%{
          "channel_mentions" => false,
          "private_messages_all" => false
        })

      conn = put(conn, "/me/settings/notification-prefs", body)

      assert %{"error" => "validation_failed", "field_errors" => fe} = json_response(conn, 422)
      assert is_map(fe)
      assert Map.has_key?(fe, "notification_prefs")
    end

    test "422 when a boolean field carries a non-boolean", %{conn: conn} do
      body = valid_prefs_wire(%{"channel_mentions" => "yes"})
      conn = put(conn, "/me/settings/notification-prefs", body)

      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    test "422 when a list field is not a list", %{conn: conn} do
      body = valid_prefs_wire(%{"channel_messages_only" => "#sbiffo"})
      conn = put(conn, "/me/settings/notification-prefs", body)

      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    # #1480 — the closed set is enforced at THIS boundary, not only in the
    # context: cic narrows the value to the union before it ever gets typed,
    # so the only writer that can reach here with garbage is one that is not
    # cic, which is exactly the writer a boundary exists for.
    test "422 when notification_sound is outside the closed set", %{conn: conn} do
      body = valid_prefs_wire(%{"notification_sound" => "airhorn"})
      conn = put(conn, "/me/settings/notification-prefs", body)

      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    test "200 for a member of the set, and the echo carries it back", %{conn: conn} do
      body = valid_prefs_wire(%{"notification_sound" => "xp_ding"})
      conn = put(conn, "/me/settings/notification-prefs", body)

      # The echo is what the drawer and the `/beep` verb both adopt, so a
      # server that persisted the value but answered with the old one would
      # leave every client one round-trip behind its own write.
      assert %{"notification_prefs" => %{"notification_sound" => "xp_ding"}} =
               json_response(conn, 200)
    end
  end

  describe "PUT preserves other settings keys" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "highlight_patterns survives a notification_prefs PUT", %{conn: conn, user: user} do
      :ok = seed_highlight_patterns({:user, user.id}, ["foo", "bar"])

      conn = put(conn, "/me/settings/notification-prefs", valid_prefs_wire())
      assert json_response(conn, 200)

      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo", "bar"]
    end
  end

  # ---------------------------------------------------------------------------
  # upload_ttl_seconds — UX-4 bucket M (2026-05-19)
  # ---------------------------------------------------------------------------

  describe "GET /me/settings/upload-ttl-seconds — auth gating" do
    test "401 without bearer", %{conn: conn} do
      conn = get(conn, "/me/settings/upload-ttl-seconds")
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 + null for an unset visitor (visitor-parity)", %{conn: conn} do
      {_, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> get("/me/settings/upload-ttl-seconds")

      assert json_response(conn, 200) == %{"upload_ttl_seconds" => nil}
    end
  end

  describe "GET /me/settings/upload-ttl-seconds — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "returns null when never persisted", %{conn: conn} do
      conn = get(conn, "/me/settings/upload-ttl-seconds")
      assert json_response(conn, 200) == %{"upload_ttl_seconds" => nil}
    end

    test "reflects the most-recent PUT", %{conn: conn, user: user} do
      {:ok, _} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 86_400)

      conn = get(conn, "/me/settings/upload-ttl-seconds")
      assert json_response(conn, 200) == %{"upload_ttl_seconds" => 86_400}
    end
  end

  describe "PUT /me/settings/upload-ttl-seconds — auth gating" do
    test "401 without bearer", %{conn: conn} do
      conn = put(conn, "/me/settings/upload-ttl-seconds", %{"upload_ttl_seconds" => 3600})
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 + persisted for a visitor (visitor-parity)", %{conn: conn} do
      {visitor, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/upload-ttl-seconds", %{"upload_ttl_seconds" => 3600})

      assert json_response(conn, 200) == %{"upload_ttl_seconds" => 3600}
      assert UserSettings.get_upload_ttl_seconds({:visitor, visitor.id}) == 3600
    end
  end

  describe "PUT /me/settings/upload-ttl-seconds — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "200 + persisted for positive integer", %{conn: conn, user: user} do
      conn = put(conn, "/me/settings/upload-ttl-seconds", %{"upload_ttl_seconds" => 43_200})
      assert json_response(conn, 200) == %{"upload_ttl_seconds" => 43_200}
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == 43_200
    end

    test "200 + cleared when body carries null", %{conn: conn, user: user} do
      {:ok, _} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 3600)

      conn = put(conn, "/me/settings/upload-ttl-seconds", %{"upload_ttl_seconds" => nil})
      assert json_response(conn, 200) == %{"upload_ttl_seconds" => nil}
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == nil
    end
  end

  describe "PUT /me/settings/upload-ttl-seconds — validation" do
    setup %{conn: conn} do
      {_, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id)}
    end

    test "422 when value is zero", %{conn: conn} do
      conn = put(conn, "/me/settings/upload-ttl-seconds", %{"upload_ttl_seconds" => 0})
      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    test "422 when value is negative", %{conn: conn} do
      conn = put(conn, "/me/settings/upload-ttl-seconds", %{"upload_ttl_seconds" => -1})
      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    test "422 when value exceeds upper bound (1 year + 1s)", %{conn: conn} do
      conn =
        put(conn, "/me/settings/upload-ttl-seconds", %{"upload_ttl_seconds" => 31_536_001})

      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    test "400 when body is missing the key entirely", %{conn: conn} do
      conn = put(conn, "/me/settings/upload-ttl-seconds", %{})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end

    test "400 when value is a string", %{conn: conn} do
      conn = put(conn, "/me/settings/upload-ttl-seconds", %{"upload_ttl_seconds" => "24h"})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end
  end

  describe "/me/settings/upload-confirm-enabled (#1883)" do
    test "401 without bearer", %{conn: conn} do
      assert json_response(get(conn, "/me/settings/upload-confirm-enabled"), 401) ==
               %{"error" => "unauthorized"}
    end

    # Visitor parity: the confirm is a cic dialog and applies to any subject,
    # so a visitor gets the same door and the same default as a user.
    test "200 + false for an unset visitor", %{conn: conn} do
      {_, session} = visitor_and_session()

      conn = conn |> put_bearer(session.id) |> get("/me/settings/upload-confirm-enabled")
      assert json_response(conn, 200) == %{"upload_confirm_enabled" => false}
    end

    test "defaults to false — the opt-IN default, never asked until switched on",
         %{conn: conn} do
      {_, session} = user_and_session()

      conn = conn |> put_bearer(session.id) |> get("/me/settings/upload-confirm-enabled")
      assert json_response(conn, 200) == %{"upload_confirm_enabled" => false}
    end

    test "PUT true round-trips, and PUT false clears back to the default", %{conn: conn} do
      {_, session} = user_and_session()
      conn = put_bearer(conn, session.id)

      on = put(conn, "/me/settings/upload-confirm-enabled", %{"upload_confirm_enabled" => true})
      assert json_response(on, 200) == %{"upload_confirm_enabled" => true}

      assert json_response(get(conn, "/me/settings/upload-confirm-enabled"), 200) ==
               %{"upload_confirm_enabled" => true}

      off = put(conn, "/me/settings/upload-confirm-enabled", %{"upload_confirm_enabled" => false})
      assert json_response(off, 200) == %{"upload_confirm_enabled" => false}
    end

    test "400 on a non-boolean body", %{conn: conn} do
      {_, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/upload-confirm-enabled", %{"upload_confirm_enabled" => "yes"})

      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end
  end

  describe "/me/settings/ban-mask-form (issue 2347)" do
    test "401 without bearer", %{conn: conn} do
      assert json_response(get(conn, "/me/settings/ban-mask-form"), 401) ==
               %{"error" => "unauthorized"}
    end

    # Visitor parity: a visitor can hold ops on a channel like anyone else,
    # and /kb reads this form for whoever runs it.
    test "200 + host for an unset visitor", %{conn: conn} do
      {_, session} = visitor_and_session()

      conn = conn |> put_bearer(session.id) |> get("/me/settings/ban-mask-form")
      assert json_response(conn, 200) == %{"ban_mask_form" => "host"}
    end

    test "defaults to host — the *!*@host ban /kb always sent", %{conn: conn} do
      {_, session} = user_and_session()

      conn = conn |> put_bearer(session.id) |> get("/me/settings/ban-mask-form")
      assert json_response(conn, 200) == %{"ban_mask_form" => "host"}
    end

    test "PUT round-trips every form, and PUT host clears back to the default", %{conn: conn} do
      {user, session} = user_and_session()
      conn = put_bearer(conn, session.id)

      for form <- ["nick", "user_host"] do
        assert json_response(put(conn, "/me/settings/ban-mask-form", %{"ban_mask_form" => form}), 200) ==
                 %{"ban_mask_form" => form}

        assert json_response(get(conn, "/me/settings/ban-mask-form"), 200) ==
                 %{"ban_mask_form" => form}
      end

      assert json_response(put(conn, "/me/settings/ban-mask-form", %{"ban_mask_form" => "host"}), 200) ==
               %{"ban_mask_form" => "host"}

      assert UserSettings.get_ban_mask_form({:user, user.id}) == :host
    end

    test "422 + field_errors on a form outside the closed set, and NOTHING is stored",
         %{conn: conn} do
      {user, session} = user_and_session()
      conn = put_bearer(conn, session.id)
      {:ok, _} = UserSettings.put_ban_mask_form({:user, user.id}, "nick")

      for bad <- ["domain", "", 1, nil] do
        resp = put(conn, "/me/settings/ban-mask-form", %{"ban_mask_form" => bad})
        assert %{"error" => "validation_failed", "field_errors" => fe} = json_response(resp, 422)
        assert Map.has_key?(fe, "ban_mask_form")
      end

      assert UserSettings.get_ban_mask_form({:user, user.id}) == :nick
    end

    test "400 when the key is missing", %{conn: conn} do
      {_, session} = user_and_session()

      conn = conn |> put_bearer(session.id) |> put("/me/settings/ban-mask-form", %{})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end
  end

  describe "GET /me/settings/show-peer-profiles — auth gating" do
    test "401 without bearer", %{conn: conn} do
      conn = get(conn, "/me/settings/show-peer-profiles")
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 + false for an unset visitor (visitor-parity)", %{conn: conn} do
      {_, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> get("/me/settings/show-peer-profiles")

      assert json_response(conn, 200) == %{"show_peer_profiles" => false}
    end
  end

  describe "GET /me/settings/show-peer-profiles — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "returns false when never persisted", %{conn: conn} do
      conn = get(conn, "/me/settings/show-peer-profiles")
      assert json_response(conn, 200) == %{"show_peer_profiles" => false}
    end

    test "reflects the most-recent PUT", %{conn: conn, user: user} do
      {:ok, _} = UserSettings.put_show_peer_profiles({:user, user.id}, true)

      conn = get(conn, "/me/settings/show-peer-profiles")
      assert json_response(conn, 200) == %{"show_peer_profiles" => true}
    end
  end

  describe "PUT /me/settings/show-peer-profiles — auth gating" do
    test "401 without bearer", %{conn: conn} do
      conn = put(conn, "/me/settings/show-peer-profiles", %{"show_peer_profiles" => true})
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 + persisted for a visitor (visitor-parity)", %{conn: conn} do
      {visitor, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/show-peer-profiles", %{"show_peer_profiles" => true})

      assert json_response(conn, 200) == %{"show_peer_profiles" => true}
      assert UserSettings.get_show_peer_profiles({:visitor, visitor.id}) == true
    end
  end

  describe "PUT /me/settings/show-peer-profiles — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "200 + persisted for true", %{conn: conn, user: user} do
      conn = put(conn, "/me/settings/show-peer-profiles", %{"show_peer_profiles" => true})
      assert json_response(conn, 200) == %{"show_peer_profiles" => true}
      assert UserSettings.get_show_peer_profiles({:user, user.id}) == true
    end

    test "200 + cleared back to false", %{conn: conn, user: user} do
      {:ok, _} = UserSettings.put_show_peer_profiles({:user, user.id}, true)

      conn = put(conn, "/me/settings/show-peer-profiles", %{"show_peer_profiles" => false})
      assert json_response(conn, 200) == %{"show_peer_profiles" => false}
      assert UserSettings.get_show_peer_profiles({:user, user.id}) == false
    end
  end

  describe "PUT /me/settings/show-peer-profiles — validation" do
    setup %{conn: conn} do
      {_, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id)}
    end

    test "400 when body is missing the key entirely", %{conn: conn} do
      conn = put(conn, "/me/settings/show-peer-profiles", %{})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end

    test "400 when value is not a boolean", %{conn: conn} do
      conn = put(conn, "/me/settings/show-peer-profiles", %{"show_peer_profiles" => "yes"})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end
  end

  describe "upload_ttl_seconds — key isolation" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "notification_prefs survives an upload_ttl_seconds PUT", %{conn: conn, user: user} do
      {:ok, _} =
        UserSettings.put_notification_prefs({:user, user.id}, %{
          channel_messages_all: false,
          channel_messages_only: ["#sbiffo"],
          channel_mentions: true,
          private_messages_all: true,
          private_messages_only: [],
          presence_online: false,
          presence_offline: false
        })

      conn = put(conn, "/me/settings/upload-ttl-seconds", %{"upload_ttl_seconds" => 3600})
      assert json_response(conn, 200)

      stored = UserSettings.get_notification_prefs({:user, user.id})
      assert stored.channel_messages_only == ["#sbiffo"]
    end
  end

  # ---------------------------------------------------------------------------
  # aliases — #385 user-defined command aliases
  # ---------------------------------------------------------------------------

  describe "GET /me/settings/aliases — auth gating" do
    test "401 without bearer", %{conn: conn} do
      conn = get(conn, "/me/settings/aliases")
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 + {} for a visitor subject (visitor-parity)", %{conn: conn} do
      {_, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> get("/me/settings/aliases")

      assert json_response(conn, 200) == %{"aliases" => %{}}
    end
  end

  describe "GET /me/settings/aliases — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "returns empty map when never persisted", %{conn: conn} do
      conn = get(conn, "/me/settings/aliases")
      assert json_response(conn, 200) == %{"aliases" => %{}}
    end

    test "reflects the most-recent PUT", %{conn: conn, user: user} do
      {:ok, _} = UserSettings.set_aliases({:user, user.id}, %{"wii" => "whois $1 $1"})

      conn = get(conn, "/me/settings/aliases")
      assert json_response(conn, 200) == %{"aliases" => %{"wii" => "whois $1 $1"}}
    end
  end

  describe "PUT /me/settings/aliases — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "200 + persisted aliases (wrapped body)", %{conn: conn, user: user} do
      body = %{"aliases" => %{"WII" => "whois $1 $1"}}
      conn = put(conn, "/me/settings/aliases", body)

      # Server lowercases the name.
      assert %{"aliases" => returned} = json_response(conn, 200)
      assert returned == %{"wii" => "whois $1 $1"}

      assert UserSettings.get_aliases({:user, user.id}) == %{"wii" => "whois $1 $1"}
    end

    test "accepts an empty aliases map (clears all)", %{conn: conn, user: user} do
      {:ok, _} = UserSettings.set_aliases({:user, user.id}, %{"wii" => "whois $1 $1"})

      conn = put(conn, "/me/settings/aliases", %{"aliases" => %{}})
      assert json_response(conn, 200) == %{"aliases" => %{}}
      assert UserSettings.get_aliases({:user, user.id}) == %{}
    end
  end

  describe "PUT /me/settings/aliases — validation + bad shape" do
    setup %{conn: conn} do
      {_, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id)}
    end

    test "422 + field_errors.aliases when a name contains whitespace", %{conn: conn} do
      conn = put(conn, "/me/settings/aliases", %{"aliases" => %{"wi i" => "whois"}})

      assert %{"error" => "validation_failed", "field_errors" => fe} = json_response(conn, 422)
      assert Map.has_key?(fe, "aliases")
    end

    test "422 when an expansion is empty", %{conn: conn} do
      conn = put(conn, "/me/settings/aliases", %{"aliases" => %{"wii" => "   "}})
      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    test "400 when the body has no aliases key", %{conn: conn} do
      conn = put(conn, "/me/settings/aliases", %{"nope" => %{}})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end

    test "400 when aliases is not a map", %{conn: conn} do
      conn = put(conn, "/me/settings/aliases", %{"aliases" => ["not", "a", "map"]})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end
  end

  describe "PUT /me/settings/aliases — visitor parity + key isolation" do
    test "200 + persisted for a visitor subject", %{conn: conn} do
      {visitor, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/aliases", %{"aliases" => %{"wii" => "whois $1 $1"}})

      assert %{"aliases" => %{"wii" => "whois $1 $1"}} = json_response(conn, 200)
      assert UserSettings.get_aliases({:visitor, visitor.id}) == %{"wii" => "whois $1 $1"}
    end

    test "highlight_patterns survives an aliases PUT", %{conn: conn} do
      {user, session} = user_and_session()
      :ok = seed_highlight_patterns({:user, user.id}, ["foo", "bar"])

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/aliases", %{"aliases" => %{"wii" => "whois $1 $1"}})

      assert json_response(conn, 200)
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo", "bar"]
    end
  end

  # ---------------------------------------------------------------------------
  # command counts — issue 2584, the order of cic's `/` menu
  # ---------------------------------------------------------------------------

  describe "GET /me/settings/command-counts" do
    test "401 without bearer", %{conn: conn} do
      conn = get(conn, "/me/settings/command-counts")
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 + {} when nothing was ever counted", %{conn: conn} do
      {_, session} = user_and_session()

      conn = conn |> put_bearer(session.id) |> get("/me/settings/command-counts")
      assert json_response(conn, 200) == %{"command_counts" => %{}}
    end

    test "200 + the stored counts", %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, _} = UserSettings.increment_command_count({:user, user.id}, "whois")
      {:ok, _} = UserSettings.increment_command_count({:user, user.id}, "whois")

      conn = conn |> put_bearer(session.id) |> get("/me/settings/command-counts")
      assert json_response(conn, 200) == %{"command_counts" => %{"whois" => 2}}
    end
  end

  describe "POST /me/settings/command-counts" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "200 + the whole map after counting the verb", %{conn: conn, user: user} do
      {:ok, _} = UserSettings.increment_command_count({:user, user.id}, "join")

      conn = post(conn, "/me/settings/command-counts", %{"verb" => "WHOIS"})

      assert json_response(conn, 200) == %{"command_counts" => %{"join" => 1, "whois" => 1}}
      assert UserSettings.get_command_counts({:user, user.id}) == %{"join" => 1, "whois" => 1}
    end

    test "422 + field_errors.command_counts on a verb with whitespace", %{conn: conn, user: user} do
      conn = post(conn, "/me/settings/command-counts", %{"verb" => "who is"})

      assert %{"error" => "validation_failed", "field_errors" => fe} = json_response(conn, 422)
      assert Map.has_key?(fe, "command_counts")
      assert UserSettings.get_command_counts({:user, user.id}) == %{}
    end

    test "400 when the body names no verb", %{conn: conn} do
      conn = post(conn, "/me/settings/command-counts", %{"nope" => "whois"})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end

    test "400 when the verb is not a string", %{conn: conn} do
      conn = post(conn, "/me/settings/command-counts", %{"verb" => 7})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end
  end

  describe "POST /me/settings/command-counts — visitor parity" do
    test "200 for a visitor subject, counted on the visitor", %{conn: conn} do
      {visitor, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> post("/me/settings/command-counts", %{"verb" => "join"})

      assert json_response(conn, 200) == %{"command_counts" => %{"join" => 1}}
      assert UserSettings.get_command_counts({:visitor, visitor.id}) == %{"join" => 1}
    end
  end

  # ===========================================================================
  # display_prefs (#449) — server-backed display preferences, so one account
  # converges its UI across devices. Wrapped-envelope endpoint mirroring
  # aliases; full-map PUT, no PATCH/diff. Five prefs: time_format,
  # colored_nicklist, presence_filter (per-channel tri-state map),
  # show_bottom_bar (#1766), and strip_formatting (#2029).
  #
  # A/B-INDEPENDENT core: font-size (Fork A, escalated to vjt) and the
  # client-side seed-up-once migration (Fork B) are NOT exercised here.
  # ===========================================================================

  # The default display-prefs wire shape (string keys, as JSON delivers them).
  defp default_display_prefs_wire do
    %{
      "time_format" => "hms",
      "colored_nicklist" => false,
      "presence_filter" => %{},
      "show_bottom_bar" => true,
      "strip_formatting" => false,
      "show_event_badge" => false,
      "bold_mentions" => true,
      "date_format" => "auto",
      "language" => "auto"
    }
  end

  describe "GET /me/settings/display-prefs — auth gating" do
    test "401 without bearer", %{conn: conn} do
      conn = get(conn, "/me/settings/display-prefs")
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 defaults for a visitor subject — visitor parity", %{conn: conn} do
      {_, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> get("/me/settings/display-prefs")

      assert %{"display_prefs" => prefs} = json_response(conn, 200)
      assert prefs == default_display_prefs_wire()
    end
  end

  describe "GET /me/settings/display-prefs — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "returns defaults when never persisted", %{conn: conn} do
      conn = get(conn, "/me/settings/display-prefs")
      assert %{"display_prefs" => prefs} = json_response(conn, 200)
      assert prefs == default_display_prefs_wire()
    end

    # The write below is deliberately the PRE-#1766 three-key body: it is what
    # a cic bundle predating the fourth key sends, and the GET has to answer
    # the complete four-key shape anyway (the missing key filled from the
    # default, not dropped and not false).
    test "reflects the most-recent PUT", %{conn: conn, user: user} do
      {:ok, _} =
        UserSettings.put_display_prefs({:user, user.id}, %{
          "time_format" => "hm",
          "colored_nicklist" => true,
          "presence_filter" => %{"libera #bofh" => "hide"}
        })

      conn = get(conn, "/me/settings/display-prefs")

      assert %{"display_prefs" => prefs} = json_response(conn, 200)

      assert prefs == %{
               "time_format" => "hm",
               "colored_nicklist" => true,
               "presence_filter" => %{"libera #bofh" => "hide"},
               "show_bottom_bar" => true,
               "bold_mentions" => true,
               "strip_formatting" => false,
               "show_event_badge" => false,
               "date_format" => "auto",
               "language" => "auto"
             }
    end

    test "carries persisted:false when never written (seed-up discriminator)", %{conn: conn} do
      conn = get(conn, "/me/settings/display-prefs")
      assert %{"persisted" => false} = json_response(conn, 200)
    end

    test "carries persisted:true after a write", %{conn: conn, user: user} do
      {:ok, _} =
        UserSettings.put_display_prefs({:user, user.id}, %{
          "time_format" => "hm",
          "colored_nicklist" => false,
          "presence_filter" => %{}
        })

      conn = get(conn, "/me/settings/display-prefs")
      assert %{"persisted" => true} = json_response(conn, 200)
    end
  end

  describe "PUT /me/settings/display-prefs — happy path" do
    setup %{conn: conn} do
      {user, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id), user: user}
    end

    test "200 + persisted (wrapped body)", %{conn: conn, user: user} do
      body = %{
        "display_prefs" => %{
          "time_format" => "hm",
          "colored_nicklist" => true,
          "presence_filter" => %{"libera #cat" => "show"}
        }
      }

      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"display_prefs" => returned} = json_response(conn, 200)
      assert returned["time_format"] == "hm"
      assert returned["colored_nicklist"] == true
      assert returned["presence_filter"] == %{"libera #cat" => "show"}

      stored = UserSettings.get_display_prefs({:user, user.id})
      assert stored.time_format == "hm"
      assert stored.presence_filter == %{"libera #cat" => "show"}
    end

    # #1766 — the fourth key through the HTTP door, both directions. The `false`
    # is the whole point of the pref, so a payload that carried the key but
    # silently normalised it back to the default would pass every other test
    # here.
    test "200 + round-trips show_bottom_bar: false", %{conn: conn, user: user} do
      body = %{"display_prefs" => Map.put(default_display_prefs_wire(), "show_bottom_bar", false)}

      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"display_prefs" => returned} = json_response(conn, 200)
      assert returned["show_bottom_bar"] == false
      assert UserSettings.get_display_prefs({:user, user.id}).show_bottom_bar == false
    end

    # A bundle predating #1766 keeps PUTting three keys. It must not start
    # 422ing the moment the server grows the fourth — that would silently break
    # the operator's OTHER display toggles until the tab reloaded.
    test "200 for a pre-#1766 three-key body (no show_bottom_bar)", %{conn: conn} do
      body = %{"display_prefs" => Map.delete(default_display_prefs_wire(), "show_bottom_bar")}

      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"display_prefs" => returned} = json_response(conn, 200)
      assert returned["show_bottom_bar"] == true
    end

    # #2029 — the fifth key through the HTTP door. `true` is the non-default
    # side here (the strip ships OFF), so a payload that carried the key and
    # normalised it away would pass every other test in this block.
    test "200 + round-trips strip_formatting: true", %{conn: conn, user: user} do
      body = %{"display_prefs" => Map.put(default_display_prefs_wire(), "strip_formatting", true)}

      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"display_prefs" => returned} = json_response(conn, 200)
      assert returned["strip_formatting"] == true
      assert UserSettings.get_display_prefs({:user, user.id}).strip_formatting == true
    end

    # The same tolerance the fourth key bought, exercised for the fifth: a
    # bundle that predates this one keeps PUTting four keys and must not start
    # 422ing — that would silently break its OTHER display toggles.
    test "200 for a four-key body (no strip_formatting)", %{conn: conn} do
      body = %{"display_prefs" => Map.delete(default_display_prefs_wire(), "strip_formatting")}

      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"display_prefs" => returned} = json_response(conn, 200)
      assert returned["strip_formatting"] == false
    end

    # issue 2167 — the seventh key through the HTTP door, and the non-default
    # side is `false` here because this default is TRUE (the bold exists
    # today). Same trap as #2029's above, mirrored: a payload that carried the
    # key and normalised it away would pass every other test in this block,
    # and the operator would watch the bold come back on the next load.
    test "200 + round-trips bold_mentions: false", %{conn: conn, user: user} do
      body = %{"display_prefs" => Map.put(default_display_prefs_wire(), "bold_mentions", false)}

      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"display_prefs" => returned} = json_response(conn, 200)
      assert returned["bold_mentions"] == false
      assert UserSettings.get_display_prefs({:user, user.id}).bold_mentions == false
    end

    # The absence tolerance, for the seventh key. `deploy-m42.sh --cic` can
    # ship a bundle ahead of the server or leave an old tab open, so a body
    # without this key must not 422 — that would break that tab's OTHER
    # display toggles — and must read back as the bold-ON default.
    test "200 for a body with no bold_mentions", %{conn: conn} do
      body = %{"display_prefs" => Map.delete(default_display_prefs_wire(), "bold_mentions")}

      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"display_prefs" => returned} = json_response(conn, 200)
      assert returned["bold_mentions"] == true
    end

    test "PUT response carries persisted:true", %{conn: conn} do
      conn = put(conn, "/me/settings/display-prefs", %{"display_prefs" => default_display_prefs_wire()})
      assert %{"persisted" => true} = json_response(conn, 200)
    end

    test "tri-state survives the HTTP round-trip — unset stays ABSENT (NON-NEGOTIABLE)",
         %{conn: conn} do
      # Only #a is pinned; #b is never mentioned (unset — follows the size
      # default client-side). The server must not coerce #b into the map.
      body = %{
        "display_prefs" => %{
          "time_format" => "hms",
          "colored_nicklist" => false,
          "presence_filter" => %{"n #a" => "hide"}
        }
      }

      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"display_prefs" => %{"presence_filter" => pf}} = json_response(conn, 200)
      assert pf == %{"n #a" => "hide"}
      refute Map.has_key?(pf, "n #b")
    end

    test "empty presence_filter clears all pins (full-map PUT semantics)", %{conn: conn, user: user} do
      {:ok, _} =
        UserSettings.put_display_prefs({:user, user.id}, %{
          "time_format" => "hms",
          "colored_nicklist" => false,
          "presence_filter" => %{"n #a" => "hide"}
        })

      conn = put(conn, "/me/settings/display-prefs", %{"display_prefs" => default_display_prefs_wire()})

      assert %{"display_prefs" => %{"presence_filter" => pf}} = json_response(conn, 200)
      assert pf == %{}
    end
  end

  describe "PUT /me/settings/display-prefs — validation + bad shape" do
    setup %{conn: conn} do
      {_, session} = user_and_session()
      {:ok, conn: put_bearer(conn, session.id)}
    end

    test "422 + field_errors.display_prefs for an unknown time_format", %{conn: conn} do
      body = %{"display_prefs" => Map.put(default_display_prefs_wire(), "time_format", "iso8601")}
      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"error" => "validation_failed", "field_errors" => fe} = json_response(conn, 422)
      assert Map.has_key?(fe, "display_prefs")
    end

    test "422 for a presence value that is neither show nor hide", %{conn: conn} do
      body = %{"display_prefs" => Map.put(default_display_prefs_wire(), "presence_filter", %{"n #a" => "maybe"})}
      conn = put(conn, "/me/settings/display-prefs", body)

      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    test "400 when the body has no display_prefs key", %{conn: conn} do
      conn = put(conn, "/me/settings/display-prefs", %{"nope" => %{}})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end

    test "400 when display_prefs is not a map", %{conn: conn} do
      conn = put(conn, "/me/settings/display-prefs", %{"display_prefs" => ["not", "a", "map"]})
      assert json_response(conn, 400) == %{"error" => "bad_request"}
    end
  end

  describe "PUT /me/settings/display-prefs — visitor parity + key isolation" do
    test "200 + persisted for a visitor subject", %{conn: conn} do
      {visitor, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/display-prefs", %{
          "display_prefs" => Map.put(default_display_prefs_wire(), "presence_filter", %{"n #v" => "hide"})
        })

      assert %{"display_prefs" => %{"presence_filter" => %{"n #v" => "hide"}}} = json_response(conn, 200)
      assert UserSettings.get_display_prefs({:visitor, visitor.id}).presence_filter == %{"n #v" => "hide"}
    end

    test "highlight_patterns survives a display_prefs PUT", %{conn: conn} do
      {user, session} = user_and_session()
      :ok = seed_highlight_patterns({:user, user.id}, ["foo", "bar"])

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/display-prefs", %{"display_prefs" => default_display_prefs_wire()})

      assert json_response(conn, 200)
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo", "bar"]
    end
  end

  # ---------------------------------------------------------------------------
  # auto_away_debounce_seconds — #348
  # ---------------------------------------------------------------------------
  #
  # The wire carries the three states as ONE scalar: `null` = no
  # preference, `0` = OFF, N = seconds. The atom lives on the context side
  # of the boundary only, so these tests are also the pin that the
  # `0 <-> :disabled` translation happens HERE and nowhere else.

  describe "GET /me/settings/auto-away-debounce-seconds" do
    test "401 without bearer", %{conn: conn} do
      conn = get(conn, "/me/settings/auto-away-debounce-seconds")
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "returns null when never persisted", %{conn: conn} do
      {_, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> get("/me/settings/auto-away-debounce-seconds")

      assert json_response(conn, 200) == %{"auto_away_debounce_seconds" => nil}
    end

    test "renders a stored delay", %{conn: conn} do
      {user, session} = user_and_session()

      {:ok, _} =
        UserSettings.put_auto_away_debounce_seconds({:user, user.id}, 120, Grappa.Subject.label({:user, user.name}))

      conn =
        conn
        |> put_bearer(session.id)
        |> get("/me/settings/auto-away-debounce-seconds")

      assert json_response(conn, 200) == %{"auto_away_debounce_seconds" => 120}
    end

    test "renders the OFF state as 0, not as null", %{conn: conn} do
      {user, session} = user_and_session()

      {:ok, _} =
        UserSettings.put_auto_away_debounce_seconds(
          {:user, user.id},
          :disabled,
          Grappa.Subject.label({:user, user.name})
        )

      conn =
        conn
        |> put_bearer(session.id)
        |> get("/me/settings/auto-away-debounce-seconds")

      assert json_response(conn, 200) == %{"auto_away_debounce_seconds" => 0}
    end
  end

  describe "PUT /me/settings/auto-away-debounce-seconds" do
    test "401 without bearer", %{conn: conn} do
      conn =
        put(conn, "/me/settings/auto-away-debounce-seconds", %{
          "auto_away_debounce_seconds" => 120
        })

      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 + persisted for an in-range delay", %{conn: conn} do
      {user, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-debounce-seconds", %{
          "auto_away_debounce_seconds" => 300
        })

      assert json_response(conn, 200) == %{"auto_away_debounce_seconds" => 300}
      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == 300
    end

    test "0 disables — stored as :disabled, echoed as 0", %{conn: conn} do
      {user, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-debounce-seconds", %{"auto_away_debounce_seconds" => 0})

      assert json_response(conn, 200) == %{"auto_away_debounce_seconds" => 0}
      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == :disabled
    end

    test "null clears back to the server default", %{conn: conn} do
      {user, session} = user_and_session()

      {:ok, _} =
        UserSettings.put_auto_away_debounce_seconds({:user, user.id}, 300, Grappa.Subject.label({:user, user.name}))

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-debounce-seconds", %{"auto_away_debounce_seconds" => nil})

      assert json_response(conn, 200) == %{"auto_away_debounce_seconds" => nil}
      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == nil
    end

    test "422 + field_errors above the accepted range", %{conn: conn} do
      {user, session} = user_and_session()
      over = UserSettings.auto_away_debounce_seconds_max() + 1

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-debounce-seconds", %{
          "auto_away_debounce_seconds" => over
        })

      assert %{"error" => "validation_failed", "field_errors" => fe} = json_response(conn, 422)
      assert Map.has_key?(fe, "auto_away_debounce_seconds")
      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == nil
    end

    test "422 below the accepted range (negative is not the OFF sentinel)", %{conn: conn} do
      {_, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-debounce-seconds", %{"auto_away_debounce_seconds" => -1})

      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    test "400 when the body carries a non-integer", %{conn: conn} do
      {_, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-debounce-seconds", %{
          "auto_away_debounce_seconds" => "120"
        })

      assert json_response(conn, 400)
    end

    test "200 + persisted for a visitor (visitor-parity at the API)", %{conn: conn} do
      {visitor, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-debounce-seconds", %{"auto_away_debounce_seconds" => 60})

      assert json_response(conn, 200) == %{"auto_away_debounce_seconds" => 60}
      assert UserSettings.get_auto_away_debounce_seconds({:visitor, visitor.id}) == 60
    end

    test "highlight_patterns survives an auto-away PUT", %{conn: conn} do
      {user, session} = user_and_session()
      :ok = seed_highlight_patterns({:user, user.id}, ["foo", "bar"])

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-debounce-seconds", %{
          "auto_away_debounce_seconds" => 120
        })

      assert json_response(conn, 200)
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo", "bar"]
    end
  end

  # ---------------------------------------------------------------------------
  # The two leave reasons (issue 2150)
  # ---------------------------------------------------------------------------
  #
  # Both endpoints have the same contract, so both get the same four
  # questions: null when unset, 200 round-trip, 422 on a value the wire
  # cannot carry, and the empty string clearing rather than storing.
  #
  # The 422 is the one that earns its keep. The guard runs at SAVE time
  # precisely so the rejection is visible in the drawer; a suite that only
  # checked the happy path would pass on an implementation that stored the
  # newline and discovered it at `/quit`, with nobody watching.

  describe "GET /me/settings/quit-part-reason" do
    test "401 without bearer", %{conn: conn} do
      assert json_response(get(conn, "/me/settings/quit-part-reason"), 401) ==
               %{"error" => "unauthorized"}
    end

    test "returns null when never persisted", %{conn: conn} do
      {_, session} = user_and_session()

      conn = conn |> put_bearer(session.id) |> get("/me/settings/quit-part-reason")

      assert json_response(conn, 200) == %{"quit_part_reason" => nil}
    end

    test "renders a stored reason", %{conn: conn} do
      {user, session} = user_and_session()

      {:ok, _} =
        UserSettings.put_quit_part_reason(
          {:user, user.id},
          "gone fishing",
          Grappa.Subject.label({:user, user.name})
        )

      conn = conn |> put_bearer(session.id) |> get("/me/settings/quit-part-reason")

      assert json_response(conn, 200) == %{"quit_part_reason" => "gone fishing"}
    end
  end

  describe "PUT /me/settings/quit-part-reason" do
    test "401 without bearer", %{conn: conn} do
      conn = put(conn, "/me/settings/quit-part-reason", %{"quit_part_reason" => "bbl"})
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "200 + persisted for a plain reason", %{conn: conn} do
      {user, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/quit-part-reason", %{"quit_part_reason" => "bbl"})

      assert json_response(conn, 200) == %{"quit_part_reason" => "bbl"}
      assert UserSettings.get_quit_part_reason({:user, user.id}) == "bbl"
    end

    test "the empty string clears it and the response says so", %{conn: conn} do
      {user, session} = user_and_session()

      {:ok, _} =
        UserSettings.put_quit_part_reason(
          {:user, user.id},
          "bbl",
          Grappa.Subject.label({:user, user.name})
        )

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/quit-part-reason", %{"quit_part_reason" => ""})

      assert json_response(conn, 200) == %{"quit_part_reason" => nil}
      assert UserSettings.get_quit_part_reason({:user, user.id}) == nil
    end

    test "422 + field_errors on a reason carrying CRLF, and NOTHING is stored", %{conn: conn} do
      {user, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/quit-part-reason", %{
          "quit_part_reason" => "bye\r\nJOIN #evil"
        })

      assert %{"error" => "validation_failed", "field_errors" => fe} = json_response(conn, 422)
      assert Map.has_key?(fe, "quit_part_reason")

      # The half that matters: a refused reason must not be half-saved.
      assert UserSettings.get_quit_part_reason({:user, user.id}) == nil
    end

    test "422 past the byte ceiling", %{conn: conn} do
      {_, session} = user_and_session()
      over = String.duplicate("a", UserSettings.leave_reason_max_bytes() + 1)

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/quit-part-reason", %{"quit_part_reason" => over})

      assert %{"error" => "validation_failed"} = json_response(conn, 422)
    end

    test "400 when the body carries a non-string", %{conn: conn} do
      {_, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/quit-part-reason", %{"quit_part_reason" => 42})

      assert json_response(conn, 400)
    end

    test "200 + persisted for a visitor (visitor-parity at the API)", %{conn: conn} do
      {visitor, session} = visitor_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/quit-part-reason", %{"quit_part_reason" => "ciao"})

      assert json_response(conn, 200) == %{"quit_part_reason" => "ciao"}
      assert UserSettings.get_quit_part_reason({:visitor, visitor.id}) == "ciao"
    end
  end

  describe "GET/PUT /me/settings/away-nick-suffix (#1894)" do
    test "401 without bearer on both verbs", %{conn: conn} do
      assert json_response(get(conn, "/me/settings/away-nick-suffix"), 401)

      assert json_response(
               put(conn, "/me/settings/away-nick-suffix", %{"away_nick_suffix" => "-away"}),
               401
             )
    end

    test "returns null when never persisted — the rename ships OFF", %{conn: conn} do
      {_, session} = user_and_session()

      conn = conn |> put_bearer(session.id) |> get("/me/settings/away-nick-suffix")

      assert json_response(conn, 200) == %{"away_nick_suffix" => nil}
    end

    test "200 + persisted, then readable back through GET", %{conn: conn} do
      {user, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/away-nick-suffix", %{"away_nick_suffix" => "-away"})

      assert json_response(conn, 200) == %{"away_nick_suffix" => "-away"}
      assert UserSettings.get_away_nick_suffix({:user, user.id}) == "-away"
    end

    test "null switches it back off and round-trips as null", %{conn: conn} do
      {user, session} = user_and_session()
      authed = put_bearer(conn, session.id)

      assert json_response(
               put(authed, "/me/settings/away-nick-suffix", %{"away_nick_suffix" => "-away"}),
               200
             ) == %{"away_nick_suffix" => "-away"}

      assert json_response(
               put(authed, "/me/settings/away-nick-suffix", %{"away_nick_suffix" => nil}),
               200
             ) == %{"away_nick_suffix" => nil}

      assert UserSettings.get_away_nick_suffix({:user, user.id}) == nil
    end

    test "422 + field_errors on a suffix that is not a legal nick tail", %{conn: conn} do
      {user, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/away-nick-suffix", %{"away_nick_suffix" => " away"})

      assert %{"error" => "validation_failed", "field_errors" => fe} = json_response(conn, 422)
      assert Map.has_key?(fe, "away_nick_suffix")
      assert UserSettings.get_away_nick_suffix({:user, user.id}) == nil
    end

    test "400 when the body does not carry the key at all", %{conn: conn} do
      {_, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/away-nick-suffix", %{"nope" => "-away"})

      assert json_response(conn, 400)
    end
  end

  describe "GET/PUT /me/settings/auto-away-reason" do
    test "401 without bearer on both verbs", %{conn: conn} do
      assert json_response(get(conn, "/me/settings/auto-away-reason"), 401)

      assert json_response(
               put(conn, "/me/settings/auto-away-reason", %{"auto_away_reason" => "idle"}),
               401
             )
    end

    test "returns null when never persisted — the server keeps its own constant", %{conn: conn} do
      {_, session} = user_and_session()

      conn = conn |> put_bearer(session.id) |> get("/me/settings/auto-away-reason")

      # Explicitly NOT the constant: publishing it here would put a second
      # copy of a server-owned string in the client, to drift later.
      assert json_response(conn, 200) == %{"auto_away_reason" => nil}
    end

    test "200 + persisted, then readable back through GET", %{conn: conn} do
      {user, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-reason", %{"auto_away_reason" => "afk"})

      assert json_response(conn, 200) == %{"auto_away_reason" => "afk"}
      assert UserSettings.get_auto_away_reason({:user, user.id}) == "afk"
    end

    test "422 + field_errors on a reason carrying CRLF", %{conn: conn} do
      {user, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> put("/me/settings/auto-away-reason", %{"auto_away_reason" => "afk\r\nQUIT"})

      assert %{"error" => "validation_failed", "field_errors" => fe} = json_response(conn, 422)
      assert Map.has_key?(fe, "auto_away_reason")
      assert UserSettings.get_auto_away_reason({:user, user.id}) == nil
    end

    test "the two keys are written independently through their own doors", %{conn: conn} do
      {user, session} = user_and_session()

      conn
      |> put_bearer(session.id)
      |> put("/me/settings/quit-part-reason", %{"quit_part_reason" => "leaving"})
      |> json_response(200)

      build_conn()
      |> put_bearer(session.id)
      |> put("/me/settings/auto-away-reason", %{"auto_away_reason" => "idle"})
      |> json_response(200)

      assert UserSettings.get_quit_part_reason({:user, user.id}) == "leaving"
      assert UserSettings.get_auto_away_reason({:user, user.id}) == "idle"
    end
  end
end
