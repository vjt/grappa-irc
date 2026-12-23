defmodule GrappaWeb.AuthControllerTest do
  @moduledoc """
  REST surface for `POST /auth/login` + `DELETE /auth/logout`.

  `login` dispatches via `Grappa.Auth.IdentifierClassifier`: `@`-bearing
  identifiers route to mode-1 (admin, password REQUIRED, name-keyed
  Accounts lookup against the local-part). A plain nick is resolved
  against `Accounts` FIRST (#404): an existing account name is that
  account's credential → account login (password REQUIRED; a wrong/absent
  password is refused with `:invalid_credentials`, never a silent guest);
  a nick with NO matching account routes to the visitor path
  (`Grappa.Visitors.Login.login/2`, password OPTIONAL, bearer reused on
  anon-collision retry per W13).

  Response shape: `{token, subject: {kind: :user|:visitor, ...}}`.

  `async: false` because the visitor describe spawns Session.Server
  under the singleton supervisor — same constraint as `login_test.exs`.
  """
  use GrappaWeb.ConnCase, async: false

  import Grappa.AuthFixtures
  import Mox

  alias Grappa.{Accounts, Accounts.Session, IRCServer, Repo, UserSettings, Visitors}
  alias Grappa.Accounts.{Passkey, TOTP}
  alias Grappa.AdmissionStateHelpers
  alias Grappa.Networks.Credential
  alias Grappa.PubSub.Topic
  alias Grappa.RateLimit.FailureWindow
  alias Grappa.Repo.BusyRetry
  alias Grappa.Visitors.Visitor
  alias GrappaWeb.PasskeyOrigin

  # NetworkCircuit is ETS-backed and survives Ecto sandbox resets.
  # Clear before each test so spawn failures from one test don't trip
  # the threshold for a subsequent test that creates a network with the
  # same auto-increment id.
  setup do
    AdmissionStateHelpers.reset_network_circuit()

    :ok
  end

  defp setup_visitor_network(port),
    do: network_with_server(port: port, slug: "azzurra", visitor_enabled: true)

  defp feed_001(server, nick),
    do: IRCServer.feed(server, ":irc.test.org 001 #{nick} :Welcome\r\n")

  defp stop_visitor_session(visitor_id, network_id),
    do: :ok = Grappa.Session.stop_session({:visitor, visitor_id}, network_id)

  # The door charges TWO rows, so the teardown must release two. Clearing
  # only `{ip, user_id}` leaves ten failures on the per-ADDRESS ceiling,
  # which is a process-global ETS row every test in the run shares: three
  # tests spending ten each reach `@totp_ip_max_failures` and the next
  # request from 127.0.0.1 is refused 429 whatever it was asking for.
  defp clear_totp_window(user_id) do
    :ok = FailureWindow.clear(:totp_login, {"127.0.0.1", user_id})
    :ok = FailureWindow.clear(:totp_login, "127.0.0.1")
  end

  defp arm_totp(user) do
    enrollment = TOTP.new_enrollment(user, "Grappa test")
    previous_step = System.system_time(:second) - 30
    {:ok, code} = TOTP.code_at(enrollment.secret, previous_step)
    {:ok, _} = TOTP.confirm_enrollment(user, enrollment.secret, code, previous_step)
    enrollment.secret
  end

  test "passkey second-factor options use the configured WebAuthn origin", %{conn: conn} do
    {user, password} = user_fixture_with_password()
    :ok = PasskeyOrigin.put_test_origin("https://login.example:8443")
    on_exit(fn -> PasskeyOrigin.put_test_origin(nil) end)

    key = %{1 => 2, 3 => -7, -1 => 1, -2 => <<0::256>>, -3 => <<0::256>>}

    Repo.insert!(
      Passkey.changeset(%Passkey{}, %{
        user_id: user.id,
        credential_id: <<1, 2, 3>>,
        public_key: CBOR.encode(key),
        name: "phone"
      })
    )

    user
    |> Ecto.Changeset.change(passkey_mode: :second_factor)
    |> Repo.update!()

    pending =
      conn
      |> post("/auth/login", %{"identifier" => user.name, "password" => password})
      |> json_response(202)

    assert pending["passkey_options"]["public_key"]["rp_id"] == "login.example"
  end

  describe "POST /auth/login (mode-1 admin via email)" do
    test "valid credentials → 200 + token + subject{kind: user}", %{conn: conn} do
      {user, password} = user_fixture_with_password()

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/auth/login", %{
          "identifier" => "#{user.name}@example.com",
          "password" => password
        })

      body = json_response(conn, 200)
      assert is_binary(body["token"])
      assert {:ok, _} = Ecto.UUID.cast(body["token"])
      assert body["subject"]["kind"] == "user"
      assert body["subject"]["id"] == user.id
      assert body["subject"]["name"] == user.name

      session = Repo.get(Session, body["token"])
      assert session.user_id == user.id
      assert is_nil(session.revoked_at)
    end

    # Issue 362: the client needs the language before it draws the first screen.
    test "the answer carries the stored language of the account", %{conn: conn} do
      {user, password} = user_fixture_with_password()

      {:ok, _} =
        UserSettings.put_display_prefs({:user, user.id}, %{
          "time_format" => "hms",
          "colored_nicklist" => false,
          "presence_filter" => %{},
          "language" => "it"
        })

      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(200)

      assert body["language"] == "it"
    end

    test "wrong password → 401 invalid_credentials, no session", %{conn: conn} do
      {user, _} = user_fixture_with_password()

      conn =
        post(conn, "/auth/login", %{
          "identifier" => "#{user.name}@example.com",
          "password" => "WRONG"
        })

      assert json_response(conn, 401) == %{"error" => "invalid_credentials"}
      assert session_count() == 0
    end

    test "unknown user → 401 invalid_credentials", %{conn: conn} do
      conn =
        post(conn, "/auth/login", %{
          "identifier" => "no-such-user@example.com",
          "password" => "whatever-12345"
        })

      assert json_response(conn, 401) == %{"error" => "invalid_credentials"}
      assert session_count() == 0
    end

    test "missing password (mode-1) → 401 invalid_credentials", %{conn: conn} do
      conn = post(conn, "/auth/login", %{"identifier" => "vjt@example.com"})
      assert json_response(conn, 401)["error"] == "invalid_credentials"
    end

    test "non-string identifier → 400 bad_request", %{conn: conn} do
      conn = post(conn, "/auth/login", %{"identifier" => 42, "password" => "x"})
      assert json_response(conn, 400)["error"] == "bad_request"
    end

    # A non-binary password is malformed wire input — reject it at the
    # boundary with 400 (same posture as a non-string identifier), NOT a
    # 500 FunctionClauseError from the downstream `is_binary(password)`
    # pattern-matches (account_login/3 + Login.login/2). #404 code review.
    test "non-string password → 400 bad_request", %{conn: conn} do
      conn = post(conn, "/auth/login", %{"identifier" => "vjt@example.com", "password" => 42})
      assert json_response(conn, 400)["error"] == "bad_request"
    end

    test "missing identifier → 400 bad_request", %{conn: conn} do
      conn = post(conn, "/auth/login", %{"password" => "x"})
      assert json_response(conn, 400)["error"] == "bad_request"
    end

    # `client_id` is persisted on the session row for the #117
    # attach-to-existing-session path (one identity, N clients) and audit
    # — NOT for admission (the per-(client, network) cap was retired in
    # #171 in favour of a per-source-IP cap). The admin branch must still
    # thread `current_client_id` onto the row like the visitor branch,
    # else a re-login from the same device can't reattach.
    test "writes X-Grappa-Client-Id to the session row", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      client_id = "44c2ab8a-cb38-4960-b92a-a7aefb190387"

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-grappa-client-id", client_id)
        |> post("/auth/login", %{
          "identifier" => "#{user.name}@example.com",
          "password" => password
        })

      body = json_response(conn, 200)
      session = Repo.get(Session, body["token"])
      assert session.client_id == client_id
    end
  end

  describe "POST /auth/login + /auth/totp/verify" do
    test "enrolled account gets challenge and no bearer before valid TOTP", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      secret = arm_totp(user)

      pending =
        conn
        |> post("/auth/login", %{
          "identifier" => "#{user.name}@example.com",
          "password" => password
        })
        |> json_response(202)

      assert pending["two_factor_required"] == true
      assert is_binary(pending["challenge_token"])
      refute Map.has_key?(pending, "token")
      assert session_count() == 0

      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))

      body =
        conn
        |> post("/auth/totp/verify", %{
          "challenge_token" => pending["challenge_token"],
          "code" => code
        })
        |> json_response(200)

      assert is_binary(body["token"])
      assert body["subject"]["id"] == user.id
      assert session_count() == 1
    end

    # #1374 P-S3 — the 2FA door was the ONE second-factor path with no
    # `BusyRetry` anywhere: `verify_second_factor/3` called `TOTP.verify/3`
    # bare, and `TOTP.verify/3` is the #524 shape exactly (a `Repo.get!` READ
    # then a conditional `update_all` WRITE inside one DEFERRED transaction).
    # A transient busy there surfaced as an uncaught `Exqlite.Error` — a 500
    # at the login door, where #518 promises a typed 503.
    #
    # The Sandbox cannot raise a real SQLITE_BUSY (pool_size 1, no
    # self-contention), hence the seam. Armed AFTER the password step so the
    # faults can only land on the verify request.
    test "sustained DB busy at the TOTP door is a typed 503, not a 500", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      secret = arm_totp(user)
      on_exit(fn -> clear_totp_window(user.id) end)

      pending =
        conn
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))

      # `arm_totp/1` already spent the PREVIOUS step, so the pre-state is a
      # non-nil step — read it rather than assume nil, or the assertion below
      # would pass against a value the enrolment set.
      armed_step = Repo.get!(Grappa.Accounts.User, user.id).totp_last_used_step
      assert is_integer(armed_step)

      BusyRetry.inject_transient_faults(10_000)

      degraded =
        post(conn, "/auth/totp/verify", %{
          "challenge_token" => pending["challenge_token"],
          "code" => code
        })

      assert json_response(degraded, 503) == %{"error" => "db_unavailable"}

      # Degraded, not half-spent: no bearer, and the TOTP step was NOT
      # consumed — the code is still redeemable once the DB frees up. A
      # rolled-back transaction is what makes that true.
      assert session_count() == 0
      assert Repo.get!(Grappa.Accounts.User, user.id).totp_last_used_step == armed_step
    end

    test "invalid TOTP never mints a bearer", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      _ = arm_totp(user)

      pending =
        conn
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      rejected =
        post(conn, "/auth/totp/verify", %{
          "challenge_token" => pending["challenge_token"],
          "code" => "000000"
        })

      assert json_response(rejected, 401) == %{"error" => "invalid_two_factor"}
      assert session_count() == 0
    end

    test "challenge is bound to source client", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      secret = arm_totp(user)

      pending =
        conn
        |> put_req_header("x-grappa-client-id", "11111111-1111-4111-8111-111111111111")
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))

      rejected =
        conn
        |> put_req_header("x-grappa-client-id", "22222222-2222-4222-8222-222222222222")
        |> post("/auth/totp/verify", %{
          "challenge_token" => pending["challenge_token"],
          "code" => code
        })

      assert json_response(rejected, 401) == %{"error" => "invalid_two_factor"}
      assert session_count() == 0
    end

    test "valid TOTP clears its failure window", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      secret = arm_totp(user)
      key = {"127.0.0.1", user.id}

      for _ <- 1..9, do: FailureWindow.record_failure(:totp_login, key, :timer.minutes(15))

      pending =
        conn
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))

      conn
      |> post("/auth/totp/verify", %{
        "challenge_token" => pending["challenge_token"],
        "code" => code
      })
      |> json_response(200)

      assert :ok = FailureWindow.check(:totp_login, key, 1)
    end

    test "replayed TOTP is rejected", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      secret = arm_totp(user)
      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))

      pending1 =
        conn
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      assert conn
             |> post("/auth/totp/verify", %{
               "challenge_token" => pending1["challenge_token"],
               "code" => code
             })
             |> json_response(200)

      pending2 =
        conn
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      replay =
        post(conn, "/auth/totp/verify", %{
          "challenge_token" => pending2["challenge_token"],
          "code" => code
        })

      assert json_response(replay, 401) == %{"error" => "invalid_two_factor"}
      assert session_count() == 1
    end
  end

  # The second factor's own brute-force bound. The sibling mode-1 describe
  # proves it for the PASSWORD door; this is the same claim for the TOTP
  # door, which guards a 10^6 space and so needs it more, not less.
  #
  # Note what the loop below relies on: ONE challenge token answers all
  # eleven requests. The challenge is a `Phoenix.Token`, so it is REUSABLE
  # for its whole 300s window — only the TOTP code is one-shot (see
  # "replayed TOTP is rejected" above). That is the intended UX (a typo
  # must not cost the password round trip) and it is exactly why the
  # window needs a counter: without one, a single post-password token is
  # an unlimited oracle.
  describe "POST /auth/totp/verify throttle (:totp_login)" do
    test "the 11th attempt is 429 too_many_attempts even with the correct code", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      on_exit(fn -> clear_totp_window(user.id) end)
      secret = arm_totp(user)
      wrong = wrong_totp_code(secret, System.system_time(:second))

      pending =
        conn
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      for _ <- 1..10 do
        assert conn
               |> post("/auth/totp/verify", %{
                 "challenge_token" => pending["challenge_token"],
                 "code" => wrong
               })
               |> json_response(401) == %{"error" => "invalid_two_factor"}
      end

      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))

      assert conn
             |> post("/auth/totp/verify", %{
               "challenge_token" => pending["challenge_token"],
               "code" => code
             })
             |> json_response(429) == %{"error" => "too_many_attempts"}

      assert session_count() == 0
    end

    test "a fresh account is unaffected by another's exhausted window", %{conn: conn} do
      {spent, spent_password} = user_fixture_with_password()
      on_exit(fn -> clear_totp_window(spent.id) end)
      spent_secret = arm_totp(spent)
      wrong = wrong_totp_code(spent_secret, System.system_time(:second))

      spent_pending =
        conn
        |> post("/auth/login", %{"identifier" => spent.name, "password" => spent_password})
        |> json_response(202)

      for _ <- 1..10 do
        post(conn, "/auth/totp/verify", %{
          "challenge_token" => spent_pending["challenge_token"],
          "code" => wrong
        })
      end

      {user, password} = user_fixture_with_password()
      secret = arm_totp(user)

      pending =
        conn
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))

      assert conn
             |> post("/auth/totp/verify", %{
               "challenge_token" => pending["challenge_token"],
               "code" => code
             })
             |> json_response(200)
    end
  end

  # The post-password challenge is deliberately short-lived: it is handed
  # out BEFORE the second factor is proven, so anything that leaks one — a
  # proxy log, a crash report, a shared screen — hands over half a login.
  # 300s is the whole bound, and nothing but `max_age:` enforces it.
  #
  # These mint the token directly because the age is the subject and a
  # token obtained from `/auth/login` is always fresh. That duplicates the
  # controller's private salt here, so the second test is not decoration:
  # it runs the SAME helper with a current timestamp and demands a bearer.
  # Drift the salt, the payload shape, or the binding and the control goes
  # red — a wrong salt reads as `invalid_two_factor`, never as an accepted
  # login, so this pair cannot quietly test nothing.
  describe "POST /auth/totp/verify challenge lifetime" do
    @totp_challenge_salt "account-totp-login-v1"
    @totp_challenge_max_age_seconds 300

    test "a challenge older than its window is refused as expired", %{conn: conn} do
      {user, _} = user_fixture_with_password()
      secret = arm_totp(user)
      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))
      stale = System.system_time(:second) - @totp_challenge_max_age_seconds - 1

      refused =
        post(conn, "/auth/totp/verify", %{
          "challenge_token" => totp_challenge_token(user, conn, stale),
          "code" => code
        })

      assert json_response(refused, 401) == %{"error" => "two_factor_challenge_expired"}
      assert session_count() == 0
    end

    test "a challenge inside its window still mints the bearer", %{conn: conn} do
      {user, _} = user_fixture_with_password()
      secret = arm_totp(user)
      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))
      fresh = System.system_time(:second) - @totp_challenge_max_age_seconds + 30

      body =
        conn
        |> post("/auth/totp/verify", %{
          "challenge_token" => totp_challenge_token(user, conn, fresh),
          "code" => code
        })
        |> json_response(200)

      assert body["subject"]["id"] == user.id
      assert session_count() == 1
    end
  end

  defp totp_challenge_token(user, conn, signed_at) do
    Phoenix.Token.sign(
      GrappaWeb.Endpoint,
      @totp_challenge_salt,
      {user.id, GrappaWeb.RemoteIP.format(conn), conn.assigns[:current_client_id]},
      signed_at: signed_at
    )
  end

  # A code that no step in `matching_step/3`'s ±1 window accepts, and one
  # step further out on each side so a 30s boundary crossed mid-test can't
  # turn it valid. Derived from the production generator rather than
  # hardcoded: "000000" is a real code once every 10^6 enrollments.
  defp wrong_totp_code(secret, now) do
    accepted =
      for step_offset <- -2..2 do
        {:ok, code} = TOTP.code_at(secret, now + step_offset * 30)
        code
      end

    # Pigeonhole: five codes are accepted, so one of the first six
    # numbers is not among them.
    Enum.find_value(0..length(accepted), fn n ->
      candidate = n |> Integer.to_string() |> String.pad_leading(6, "0")
      if candidate not in accepted, do: candidate
    end)
  end

  # #404 — an account holder who types their BARE account name (no `@`)
  # must get an ACCOUNT session, not a silently-provisioned guest. Pre-fix
  # the dispatch keyed SOLELY on `@` presence, so a bare account name
  # routed to the visitor path: with a visitor network enabled it minted a
  # guest holding the account's nick (silent wrong identity + a 409 on the
  # next attempt), and with none enabled it 503'd — either way the account
  # holder could never log in with their real name. The fix resolves the
  # nick against `Accounts` FIRST: an existing account name is the
  # account's credential (verify → user session; refuse on mismatch), and
  # a name with NO matching account still routes to the visitor path.
  #
  # No visitor network is set up here, so the assertions are deterministic
  # + synchronous — the fixed account path never touches IRC (it mints only
  # an accounts_sessions row, like the mode-1 email branch). A bare nick
  # with no matching account → visitor is covered by the anon (case 1)
  # test in the visitor describe below (that nick has no user fixture).
  describe "POST /auth/login (bare account name — #404)" do
    test "bare account name + correct password → 200 + user session (not guest)",
         %{conn: conn} do
      {user, password} = user_fixture_with_password()

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})

      body = json_response(conn, 200)
      assert body["subject"]["kind"] == "user"
      assert body["subject"]["id"] == user.id
      assert body["subject"]["name"] == user.name

      session = Repo.get(Session, body["token"])
      assert session.user_id == user.id
      assert is_nil(session.visitor_id)
      assert is_nil(session.revoked_at)
    end

    test "a case-variant spelling of the account name takes the account door (#1353)",
         %{conn: conn} do
      # The dispatch asks `Accounts.get_user_by_name/1` which door this
      # identifier belongs to, and the account name is an identity key,
      # so the answer does not depend on how the holder capitalised it.
      # No visitor network is configured in this describe, so the visitor
      # door is not merely unlikely here — it is unreachable, and the 200
      # below could not come from it.
      {user, password} = user_fixture_with_password()
      typed = String.upcase(user.name)

      # The fixture picks the stored spelling, so pin the pre-state: if a
      # future fixture name were already upper-case this test would still
      # pass while asserting nothing.
      refute typed == user.name

      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/auth/login", %{"identifier" => typed, "password" => password})
        |> json_response(200)

      assert body["subject"]["kind"] == "user"
      assert body["subject"]["id"] == user.id
      # The envelope carries the STORED spelling, not the typed one.
      assert body["subject"]["name"] == user.name

      session = Repo.get(Session, body["token"])
      assert session.user_id == user.id
      assert is_nil(session.visitor_id)
    end

    test "bare account name + wrong password → 401 invalid_credentials, no guest provisioned",
         %{conn: conn} do
      {user, _} = user_fixture_with_password()

      conn = post(conn, "/auth/login", %{"identifier" => user.name, "password" => "WRONG"})

      assert json_response(conn, 401) == %{"error" => "invalid_credentials"}
      assert session_count() == 0
    end

    test "bare account name + no password → 401 invalid_credentials (account requires password)",
         %{conn: conn} do
      {user, _} = user_fixture_with_password()

      conn = post(conn, "/auth/login", %{"identifier" => user.name})

      assert json_response(conn, 401)["error"] == "invalid_credentials"
      assert session_count() == 0
    end
  end

  describe "POST /auth/login (visitor via nick)" do
    test "anon (case 1) → 200 + subject{kind: visitor}", %{conn: conn} do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {network, _} = setup_visitor_network(port)

      task = Task.async(fn -> post(conn, "/auth/login", %{"identifier" => "vjt"}) end)

      :ok = IRCServer.await_handshake(server, 1_000)
      feed_001(server, "vjt")

      result = Task.await(task, 10_000)
      body = json_response(result, 200)

      assert is_binary(body["token"])
      assert body["subject"]["kind"] == "visitor"
      # #211 phase 7 — the login subject wire is {id, registered, kind};
      # nick DROPPED (visitors are multi-network; per-network nick on GET
      # /networks). A fresh anon visitor is not registered.
      refute Map.has_key?(body["subject"], "nick")
      assert body["subject"]["registered"] == false
      # #211 phase 6 — the singular subject `network_slug` is off the wire too.
      refute Map.has_key?(body["subject"], "network_slug")

      v = Visitors.resolve_identity_by_nick("vjt", network.id)
      stop_visitor_session(v.id, network.id)
    end

    test "malformed nick → 400 malformed_nick", %{conn: conn} do
      conn = post(conn, "/auth/login", %{"identifier" => "9bad"})
      assert json_response(conn, 400)["error"] == "malformed_nick"
    end

    # #472 — a visitor login on a server with NO visitor_enabled network must
    # return the designed 503 network_unconfigured, NOT an opaque 500 that is
    # indistinguishable from a genuine crash. Both resolve lookups
    # (`list_visitor_autoconnect` / `list_visitor_enabled`) come back empty —
    # the state every fresh install starts in, and the #469 staging box that
    # filed the bug. No IRCServer / probe: the empty lookups return in ~ms, so
    # unlike the connect/welcome timeouts noted below this asserts cheaply at
    # the controller (the login-level atom is already covered in login_test).
    test "no visitor network configured → 503 network_unconfigured (#472)", %{conn: conn} do
      conn = post(conn, "/auth/login", %{"identifier" => "ospite123"})
      assert json_response(conn, 503)["error"] == "network_unconfigured"
    end

    # #523 / #518 — a visitor login whose provisioning write can't ride out a
    # sustained transient busy must return a clean 503, NOT the opaque 500 the
    # `visitor_error_response/4` catch-all (`:internal`) would render. This pins
    # the ORDER: the `:db_unavailable` clause sits ABOVE the catch-all, and a
    # regression that drops it below (or removes it) silently downgrades to 500.
    # `create_anon` is the first BusyRetry-wrapped op the provision path reaches,
    # and it fails BEFORE the IRC probe — so no server/Task.async is needed. The
    # :test-only per-process fault seam forces the busy (auto-clears with the
    # test process).
    test "visitor login → 503 db_unavailable (not 500) under sustained transient DB busy",
         %{conn: conn} do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {_, _} = setup_visitor_network(port)

      BusyRetry.inject_transient_faults(10_000)

      conn = post(conn, "/auth/login", %{"identifier" => "vjt"})

      assert conn.status == 503
      assert json_response(conn, 503)["error"] == "db_unavailable"
      assert get_resp_header(conn, "retry-after") == ["1"]
    end

    # #138 — mobile Chrome/Android soft keyboards inject a trailing space
    # (or other surrounding whitespace / non-printable control chars) into
    # the login field via autocapitalize/autocorrect/autofill. Pre-fix that
    # tripped the anchored nick regex → 400 malformed_nick before the
    # password check, so a legit visitor could not log in from a phone. The
    # controller now sanitizes the identifier (trim surrounding whitespace +
    # strip control chars) at the boundary BEFORE classification, so a nick
    # with a trailing space logs in as the trimmed nick.
    test "nick with a trailing space is trimmed → 200 + subject{nick: trimmed}", %{conn: conn} do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {network, _} = setup_visitor_network(port)

      task = Task.async(fn -> post(conn, "/auth/login", %{"identifier" => "vjt "}) end)

      :ok = IRCServer.await_handshake(server, 1_000)
      feed_001(server, "vjt")

      result = Task.await(task, 10_000)
      body = json_response(result, 200)

      assert body["subject"]["kind"] == "visitor"
      # #211 phase 7 — nick is off the login subject wire; assert the
      # trimmed nick landed on the credential via the identity resolver.
      v = Visitors.resolve_identity_by_nick("vjt", network.id)
      assert v
      stop_visitor_session(v.id, network.id)
    end

    # M-web-3: captcha_token shape validation. Reject non-binary or
    # oversize tokens at the boundary BEFORE any Login.login/2 work
    # (which would forward the abuse-shaped payload to the Turnstile /
    # HCaptcha verify endpoint). 4096-byte cap is generous for any
    # legitimate provider token (Turnstile tokens are ~600 bytes,
    # HCaptcha ~1600); anything larger is abuse-shaped.
    test "captcha_token > 4096 bytes → 400 bad_request", %{conn: conn} do
      huge = String.duplicate("a", 4097)
      conn = post(conn, "/auth/login", %{"identifier" => "vjt", "captcha_token" => huge})
      assert json_response(conn, 400)["error"] == "bad_request"
    end

    test "non-binary captcha_token → 400 bad_request", %{conn: conn} do
      conn = post(conn, "/auth/login", %{"identifier" => "vjt", "captcha_token" => 42})
      assert json_response(conn, 400)["error"] == "bad_request"
    end

    # W3: regression — visitor path used to re-read `conn.params["captcha_token"]`
    # raw (after the validate_captcha_token plug had already run on `login/2`).
    # The two reads opened the door to a future divergence where the plug
    # validates but the visitor branch consumes a different value. Pin the
    # boundary contract: every shape rejected by validate_captcha_token MUST
    # 400 BEFORE any Login.login/2 work, regardless of which branch
    # IdentifierClassifier dispatches to (visitor included).
    #
    # Only the non-binary shape is pinned here. The oversize shape of the
    # same contract is the M-web-3 test above — same describe, same
    # `identifier: "vjt"`, so it already dispatches through this visitor
    # branch. A second copy asserted nothing the first did not (#1397).
    test "visitor branch — non-binary captcha_token also 400 bad_request (W3)",
         %{conn: conn} do
      # `vjt` (no `@`) routes through IdentifierClassifier → :nick →
      # visitor_login/4. Pre-W3 this path may have skipped the plug if a
      # future maintainer added a sibling entry-point; post-W3 the
      # captcha_token is passed as an explicit param so the validated
      # value is the only source.
      conn = post(conn, "/auth/login", %{"identifier" => "vjt", "captcha_token" => [1, 2, 3]})
      assert json_response(conn, 400)["error"] == "bad_request"
    end

    test "captcha_required → 400 captcha_required + site_key (FallbackController wire shape)",
         %{conn: conn} do
      # T31 Plan 2 Task 6: assert that an admission flow which surfaces
      # `:captcha_required` from the captcha provider lands as the
      # canonical wire shape — 400 `{"error":"captcha_required",
      # "site_key":<binary>, "provider":<wire>}` — through the
      # FallbackController. Complements the direct dispatch test in
      # `fallback_controller_test.exs`; this one exercises the full
      # AuthController -> Visitors.Login -> Admission.verify_captcha
      # -> {:error, :captcha_required} -> FallbackController path.
      #
      # Captcha provider is swapped to CaptchaMock (Mox) that returns
      # {:error, :captcha_required} for this call. `verify_captcha/2`
      # reads provider via `Grappa.Admission.Config.config/0` —
      # `:persistent_term`-backed snapshot — swap pattern mirrors
      # TurnstileTest / HCaptchaTest. Site key is set in the same
      # `put_test_config/1` so the wire body carries the operator-set
      # value (Task 13.A: boot-snapshot read in FallbackController).
      # Restored on `on_exit`. The wire `provider` field is now delegated
      # to `Admission.captcha_provider_wire/0` which calls `wire_name/0`
      # on the configured impl. CaptchaMock stubs `wire_name` to return
      # "disabled", exercising the full dispatch path.
      pt_key = {Grappa.Admission.Config, :config}
      original_pt = :persistent_term.get(pt_key, :__unset__)

      Grappa.Admission.Config.put_test_config(%Grappa.Admission.Config{
        captcha_provider: Grappa.Admission.CaptchaMock,
        captcha_secret: "test-secret",
        captcha_site_key: "test-site-key-123",
        turnstile_endpoint: "unused",
        hcaptcha_endpoint: "unused"
      })

      on_exit(fn ->
        case original_pt do
          :__unset__ -> :persistent_term.erase(pt_key)
          cfg -> :persistent_term.put(pt_key, cfg)
        end
      end)

      stub(Grappa.Admission.CaptchaMock, :verify, fn _, _ ->
        {:error, :captcha_required}
      end)

      stub(Grappa.Admission.CaptchaMock, :wire_name, fn -> "disabled" end)

      {_, _} = setup_visitor_network(IRCServer.pick_unused_port())

      conn = post(conn, "/auth/login", %{"identifier" => "fresh-anon"})

      body = json_response(conn, 400)
      assert body["error"] == "captcha_required"
      assert body["site_key"] == "test-site-key-123"
      assert body["provider"] == "disabled"
    end

    test "ip_cap_exceeded (nil-client bypass) → 503 too_many_sessions", %{conn: conn} do
      # #171: the visitor-login path carries NO x-grappa-client-id, so the
      # per-client cap short-circuits to :ok by construction — the bug that
      # let one source IP open unbounded concurrent visitor sessions. Seed
      # one existing visitor session at the test conn's source IP
      # (127.0.0.1), cap max_per_ip=1, then a SECOND distinct visitor
      # login from the SAME IP with NO client-id must 503. Since the client
      # cap can't fire on a nil client, the rejection can only be the ip
      # cap — and it reuses the same too_many_sessions envelope (cic
      # unchanged, keys on the wire string not the atom).
      {_, _} = setup_visitor_network(IRCServer.pick_unused_port())

      {:ok, net} = Grappa.Networks.find_or_create_network(%{slug: "azzurra"})

      {:ok, capped_net} =
        net
        |> Grappa.Networks.Network.changeset(%{max_per_ip: 1})
        |> Repo.update()

      {:ok, existing_visitor} =
        Visitors.find_or_provision_anon("ipcap_existing", capped_net.slug, "127.0.0.1")

      # Existing session carries NO client_id — the nil-client bypass path.
      {:ok, _} =
        Accounts.create_session({:visitor, existing_visitor.id}, "127.0.0.1", nil, [])

      # Second login, distinct nick, NO x-grappa-client-id header.
      conn = post(conn, "/auth/login", %{"identifier" => "ipcap_new"})

      assert json_response(conn, 503) == %{"error" => "too_many_sessions"}
    end

    test "upstream unreachable → 502 upstream_unreachable", %{conn: conn} do
      port = IRCServer.pick_unused_port()
      {network, _} = setup_visitor_network(port)

      conn = post(conn, "/auth/login", %{"identifier" => "vjt"})
      assert json_response(conn, 502)["error"] == "upstream_unreachable"
      # #211 phase 7 — no identity provisioned: the credential-first resolver
      # returns nil (no visitor credential holds the nick on this network).
      assert is_nil(Visitors.resolve_identity_by_nick("vjt", network.id))
    end

    test "every nick candidate in use → 409 nick_in_use (#40)", %{conn: conn} do
      # Upstream completes the TCP/registration handshake then rejects the
      # chosen nick with 433 ERR_NICKNAMEINUSE instead of 001. Pre-#40 this
      # surfaced as the generic 502 upstream_unreachable ("handshake didn't
      # complete" in cic).
      #
      # #676 — a SINGLE 433 no longer reaches here: the FSM retries under
      # `vjt_` and the login succeeds. The 409 is now the END of the
      # fallback ladder, so this fake must reject every candidate. The echo
      # carries the nick the server rejected, as a real ircd's would.
      nick_in_use_handler = fn state, line ->
        if String.starts_with?(line, "NICK ") do
          nick = line |> String.trim() |> String.trim_leading("NICK ")
          {:reply, ":irc.test.org 433 * #{nick} :Nickname is already in use\r\n", state}
        else
          {:reply, nil, state}
        end
      end

      {_, port} = IRCServer.start_server(nick_in_use_handler)
      {network, _} = setup_visitor_network(port)

      conn = post(conn, "/auth/login", %{"identifier" => "vjt"})

      assert json_response(conn, 409)["error"] == "nick_in_use"
      assert is_nil(Visitors.resolve_identity_by_nick("vjt", network.id))
    end

    test "anon collision (no bearer) → 409 anon_collision + Retry-After",
         %{conn: conn} do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {network, _} = setup_visitor_network(port)

      {:ok, v} = Visitors.find_or_provision_anon("vjt", "azzurra", "5.6.7.8")

      conn = post(conn, "/auth/login", %{"identifier" => "vjt"})

      assert json_response(conn, 409)["error"] == "anon_collision"
      assert [retry_after] = get_resp_header(conn, "retry-after")
      assert {ra, ""} = Integer.parse(retry_after)
      assert ra > 0 and ra <= 48 * 3600

      stop_visitor_session(v.id, network.id)
    end

    test "anon collision token reuse → 200 + rotated token", %{conn: conn} do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {network, _} = setup_visitor_network(port)

      {:ok, v} = Visitors.find_or_provision_anon("vjt", "azzurra", "5.6.7.8")
      {:ok, prior} = Accounts.create_session({:visitor, v.id}, "5.6.7.8", "ua", [])

      conn =
        conn
        |> put_bearer(prior.id)
        |> post("/auth/login", %{"identifier" => "vjt"})

      body = json_response(conn, 200)
      assert is_binary(body["token"])
      refute body["token"] == prior.id
      assert body["subject"]["kind"] == "visitor"

      stop_visitor_session(v.id, network.id)
    end

    test "#363 incognito param provisions an ephemeral (incognito) visitor", %{conn: conn} do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {network, _} = setup_visitor_network(port)

      task =
        Task.async(fn ->
          post(conn, "/auth/login", %{"identifier" => "ghost", "incognito" => true})
        end)

      :ok = IRCServer.await_handshake(server, 1_000)
      feed_001(server, "ghost")

      resp = Task.await(task, 10_000)
      assert json_response(resp, 200)["subject"]["kind"] == "visitor"

      visitor = Visitors.resolve_identity_by_nick("ghost", network.id)
      assert visitor.incognito == true

      stop_visitor_session(visitor.id, network.id)
    end
  end

  # NOTE: 503 connect_timeout / welcome_timeout are exercised in
  # `test/grappa/visitors/login_test.exs` against `Visitors.Login.login/2`
  # directly with compressed `:login_connect_timeout_ms` /
  # `:login_welcome_timeout_ms` opts — the controller-level roundtrip
  # would burn the full 35s production probe budget per run. 500
  # :no_server ditto. (`:network_unconfigured` is instant — the two empty
  # lookups return in ~ms, no probe — so it is asserted at the controller
  # above as its designed 503, not deferred to the login-level unit; #472.)

  describe "DELETE /auth/logout" do
    test "with valid Bearer revokes session and returns 204", %{conn: conn} do
      {_, session} = user_and_session()

      conn =
        conn
        |> put_bearer(session.id)
        |> delete("/auth/logout")

      assert response(conn, 204) == ""

      reloaded = Repo.get(Session, session.id)
      refute is_nil(reloaded.revoked_at)
    end

    test "subsequent authenticate/1 on revoked token returns :revoked", %{conn: conn} do
      {_, session} = user_and_session()

      conn
      |> put_bearer(session.id)
      |> delete("/auth/logout")

      assert {:error, :revoked} = Accounts.authenticate(session.id)
    end

    test "without Bearer returns 401", %{conn: conn} do
      conn = delete(conn, "/auth/logout")
      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    # #636 — logout used to bind the revoke with `:ok = ...` over an
    # unretried `update_all`, so a SQLITE_BUSY became a MatchError 500. It is
    # ALSO the one caller in the family that must not degrade quietly: a 204
    # here tells the browser it is logged out while the bearer still
    # authenticates. So it surfaces the typed 503 and the client retries.
    test "returns 503 db_unavailable when the revoke degrades, leaving the bearer live",
         %{conn: conn} do
      {_, session} = user_and_session()
      BusyRetry.inject_transient_faults(10_000)

      conn =
        conn
        |> put_bearer(session.id)
        |> delete("/auth/logout")

      assert json_response(conn, 503) == %{"error" => "db_unavailable"}
      assert Enum.member?(Plug.Conn.get_resp_header(conn, "retry-after"), "1")

      # No lie: the session really is still usable, and the response said so.
      assert {:ok, _} = Accounts.authenticate(session.id)
    end

    test "with revoked Bearer returns 401", %{conn: conn} do
      {_, session} = user_and_session()
      :ok = Accounts.revoke_session(session.id)

      conn =
        conn
        |> put_bearer(session.id)
        |> delete("/auth/logout")

      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "visitor logout (anon) kills Session.Server AND purges visitor row per W11",
         %{conn: conn} do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {network, _} = setup_visitor_network(port)

      task =
        Task.async(fn ->
          Visitors.Login.login(
            %{
              nick: "vjt",
              password: nil,
              ident: nil,
              realname: nil,
              ip: "1.2.3.4",
              user_agent: "ua",
              token: nil,
              captcha_token: nil,
              client_id: nil
            },
            []
          )
        end)

      :ok = IRCServer.await_handshake(server, 1_000)
      feed_001(server, "vjt")

      {:ok, %{visitor: visitor, token: token}} = Task.await(task, 10_000)

      assert is_pid(Grappa.Session.whereis({:visitor, visitor.id}, network.id))

      conn
      |> put_bearer(token)
      |> delete("/auth/logout")
      |> response(204)

      assert is_nil(Grappa.Session.whereis({:visitor, visitor.id}, network.id))

      # W11: anon visitor purged co-terminus with accounts_sessions revoke.
      assert is_nil(Repo.get(Visitor, visitor.id))
    end

    test "UD5.A: visitor logout is synchronous — :DOWN arrives BEFORE 204 returns",
         %{conn: conn} do
      # The prior visitor-logout tests assert `whereis = nil` post-204 which
      # IS sync proof, but the post-condition window is loose: a quick GC pause
      # between the receive of :DOWN and the lookup hides any future regression
      # that converts `Session.stop_session/2` from a `receive {:DOWN}` to a
      # fire-and-forget cast.
      #
      # This test pins the sync contract directly via OTP monitor semantics:
      #
      #   1. We `Process.monitor(pid)` BEFORE the DELETE. By the BEAM monitor
      #      contract, when `pid` exits ALL registered monitors get a `:DOWN`
      #      message enqueued ATOMICALLY with the process exit — the test-
      #      process monitor is on that list because we registered it
      #      pre-DELETE.
      #   2. `AuthController.logout/2` calls `Session.stop_session/2` which
      #      itself blocks on `receive {:DOWN}` (its own monitor) before
      #      returning — so by the time the controller's `send_resp(:no_content)`
      #      runs, the session pid is already dead AND every monitor has
      #      received its :DOWN.
      #   3. Therefore, by the time `response(conn, 204)` returns in this
      #      test process, OUR :DOWN is already in OUR mailbox.
      #
      # The load-bearing piece is the controller's INTERNAL synchronous
      # `Session.stop_session/2`. A future refactor that drops that internal
      # `receive {:DOWN}` (e.g. because "the test monitors anyway") would
      # race the response, and `assert_received` (no wait) catches it —
      # whereas `assert_receive 100` would mask the regression by giving the
      # scheduler 100ms of slop to deliver our :DOWN AFTER the 204 came
      # back. Keep `assert_received` (no timeout) for that reason.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {network, _} = setup_visitor_network(port)

      task =
        Task.async(fn ->
          Visitors.Login.login(
            %{
              nick: "vjt",
              password: nil,
              ident: nil,
              realname: nil,
              ip: "1.2.3.4",
              user_agent: "ua",
              token: nil,
              captcha_token: nil,
              client_id: nil
            },
            []
          )
        end)

      :ok = IRCServer.await_handshake(server, 1_000)
      feed_001(server, "vjt")

      {:ok, %{visitor: visitor, token: token}} = Task.await(task, 10_000)

      pid = Grappa.Session.whereis({:visitor, visitor.id}, network.id)
      assert is_pid(pid)

      # Monitor BEFORE the DELETE so we cannot miss the :DOWN.
      ref = Process.monitor(pid)

      conn
      |> put_bearer(token)
      |> delete("/auth/logout")
      |> response(204)

      # Zero-tolerance: the :DOWN MUST already be in our mailbox.
      assert_received {:DOWN, ^ref, :process, ^pid, _reason}
    end

    test "visitor logout (registered = DETACH) keeps Session.Server up + keeps visitor row (#126)",
         %{conn: conn} do
      # #126 — a registered (NickServ-identified) visitor is a PERSISTENT
      # identity. Detach (DELETE /auth/logout) is bouncer-style: revoke
      # the web session but leave the server-side Session.Server +
      # upstream IRC connection UP. Pre-#126 logout tore the session down
      # for EVERY visitor (W11's stop_session ran for registered too);
      # the fix scopes the stop+purge teardown to ANON visitors only, so
      # a registered visitor's detach keeps the bouncer online. Quit
      # (tear down) is a separate verb (POST /session/disconnect + logout).
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {network, _} = setup_visitor_network(port)

      task =
        Task.async(fn ->
          Visitors.Login.login(
            %{
              nick: "vjt",
              password: nil,
              ident: nil,
              realname: nil,
              ip: "1.2.3.4",
              user_agent: "ua",
              token: nil,
              captcha_token: nil,
              client_id: nil
            },
            []
          )
        end)

      :ok = IRCServer.await_handshake(server, 1_000)
      feed_001(server, "vjt")

      {:ok, %{visitor: visitor, token: token}} = Task.await(task, 10_000)
      {:ok, _} = Visitors.commit_password(visitor.id, network.id, "s3cret")

      pid = Grappa.Session.whereis({:visitor, visitor.id}, network.id)
      assert is_pid(pid)
      ref = Process.monitor(pid)
      # The session is no longer torn down by logout — clean it up at
      # end-of-test so the wedged-socket respawn loop can't poison the
      # next singleton-lane test (see auth_fixtures cleanup rationale).
      on_exit(fn -> Grappa.Session.stop_session({:visitor, visitor.id}, network.id) end)

      conn
      |> put_bearer(token)
      |> delete("/auth/logout")
      |> response(204)

      # Detach must NOT tear the upstream down — no :DOWN, pid still live.
      refute_receive {:DOWN, ^ref, :process, ^pid, _reason}, 500
      assert Grappa.Session.whereis({:visitor, visitor.id}, network.id) == pid

      # Registered visitor's row stays — privacy promise: data persists
      # past detach, gated on next-login password match. #211 phase 7 —
      # registration is DERIVED from the credential (the secret lives there
      # now, not on the dropped `visitors.password_encrypted` scalar).
      assert %Visitor{} = Repo.get(Visitor, visitor.id)
      assert Grappa.Networks.Credentials.visitor_registered?(visitor.id)
    end

    test "user logout (DETACH) keeps the Session.Server up + connection_state stays :connected (#126 bug #1+#2)",
         %{conn: conn} do
      # #126 bug #1 — detach used to call stop_all_user_sessions, tearing
      # the upstream down. bug #2 — that teardown never transitioned
      # connection_state nor broadcast, so the credential stayed
      # :connected while the live pid was gone (a textbook "DB state and
      # live state are separate sources of truth" violation). Detach as
      # the ABSENCE of teardown fixes both: the session stays up, so
      # DB == live (connection_state :connected AND whereis returns the
      # live pid).
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      user = user_fixture()
      {network, _} = network_with_server(port: port)
      _ = credential_fixture(user, network)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      ref = Process.monitor(pid)

      {:ok, session} = Accounts.create_session({:user, user.id}, "1.2.3.4", nil, [])

      conn
      |> put_bearer(session.id)
      |> delete("/auth/logout")
      |> response(204)

      # No teardown: no :DOWN, the registry entry + live pid survive.
      refute_receive {:DOWN, ^ref, :process, ^pid, _reason}, 500
      assert Grappa.Session.whereis({:user, user.id}, network.id) == pid

      # DB == live: the desync is gone — the credential is genuinely
      # :connected and backed by a live pid.
      cred = Repo.get_by(Credential, user_id: user.id, network_id: network.id)
      assert cred.connection_state == :connected

      # #498 — the registry entry's VALUE carries the session's live IRC
      # nick (published by Session.Server.publish_live_nick/1 so
      # current_nick/2 is a cheap ETS read, no GenServer round-trip). DETACH
      # keeps the entry AND its live-nick value intact. No rename happens in
      # this test, so the live nick equals the configured credential nick.
      # Read through current_nick/2, the value's contract: issue 2597 widened
      # the value itself to `{nick, label, registered?}`.
      assert Grappa.Session.current_nick({:user, user.id}, network.id) == {:ok, cred.nick}
    end

    test "user logout (DETACH) keeps ALL the user's bindings up (#126)", %{conn: conn} do
      {server1, port1} = IRCServer.start_server(IRCServer.passthrough_handler())
      {server2, port2} = IRCServer.start_server(IRCServer.passthrough_handler())

      user = user_fixture()
      {network1, _} = network_with_server(port: port1)
      {network2, _} = network_with_server(port: port2)
      _ = credential_fixture(user, network1)
      _ = credential_fixture(user, network2)

      pid1 = start_session_for(user, network1)
      pid2 = start_session_for(user, network2)
      :ok = IRCServer.await_handshake(server1, 1_000)
      :ok = IRCServer.await_handshake(server2, 1_000)
      ref1 = Process.monitor(pid1)
      ref2 = Process.monitor(pid2)

      {:ok, session} = Accounts.create_session({:user, user.id}, "1.2.3.4", nil, [])

      conn
      |> put_bearer(session.id)
      |> delete("/auth/logout")
      |> response(204)

      refute_receive {:DOWN, ^ref1, :process, ^pid1, _reason}, 300
      refute_receive {:DOWN, ^ref2, :process, ^pid2, _reason}, 300

      assert Grappa.Session.whereis({:user, user.id}, network1.id) == pid1
      assert Grappa.Session.whereis({:user, user.id}, network2.id) == pid2
    end

    test "user logout broadcasts \"disconnect\" to user_socket id-topic",
         %{conn: conn} do
      # H2: server-side WS termination. Phoenix's UserSocket transport
      # is subscribed to its id-topic at connect time
      # (`UserSocket.id/1` => `"user_socket:#{user_name}"`); a
      # `"disconnect"` event there triggers
      # `Phoenix.Socket.__info__/2` => `{:stop, {:shutdown,
      # :disconnected}, _}`, terminating the live WS. Without this
      # broadcast a logged-out browser keeps receiving PubSub pushes
      # until the next reconnect — bearer revocation is mid-flight,
      # not just connect-time.
      #
      # Test approach: the conn-test process subscribes to the
      # id-topic directly (no live UserSocket process needed) and
      # asserts the canonical `Phoenix.Socket.Broadcast` shape
      # arrives. End-to-end transport-process termination is Phoenix
      # framework behavior — covered by their own test suite — and
      # not the unit under test (`AuthController.logout/2`).
      {user, session} = user_and_session()
      :ok = GrappaWeb.Endpoint.subscribe("user_socket:#{user.name}")

      conn
      |> put_bearer(session.id)
      |> delete("/auth/logout")
      |> response(204)

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: topic,
                       event: "disconnect",
                       payload: %{}
                     },
                     500

      assert topic == "user_socket:#{user.name}"
    end

    test "visitor logout broadcasts \"disconnect\" to visitor user_socket id-topic",
         %{conn: conn} do
      # H2 visitor branch — id-topic shape mirrors `UserSocket.id/1`'s
      # visitor branch (`"user_socket:visitor:#{visitor.id}"`). Uses a
      # bare visitor + session pair (no live IRC fake) — the
      # degenerate "no live Session.Server / network row missing"
      # path still flows through `maybe_disconnect_socket/1` and is
      # the cheapest fixture that proves the broadcast.
      {visitor, session} = visitor_and_session()
      :ok = GrappaWeb.Endpoint.subscribe("user_socket:visitor:#{visitor.id}")

      ExUnit.CaptureLog.capture_log(fn ->
        conn
        |> put_bearer(session.id)
        |> delete("/auth/logout")
        |> response(204)
      end)

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: topic,
                       event: "disconnect",
                       payload: %{}
                     },
                     500

      assert topic == "user_socket:visitor:#{visitor.id}"
    end

    test "visitor logout when network/credential removed mid-session still 204s + purges",
         %{conn: conn} do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {network, _} = setup_visitor_network(port)

      task =
        Task.async(fn ->
          Visitors.Login.login(
            %{
              nick: "vjt",
              password: nil,
              ident: nil,
              realname: nil,
              ip: "1.2.3.4",
              user_agent: "ua",
              token: nil,
              captcha_token: nil,
              client_id: nil
            },
            []
          )
        end)

      :ok = IRCServer.await_handshake(server, 1_000)
      feed_001(server, "vjt")

      {:ok, %{visitor: visitor, token: token}} = Task.await(task, 10_000)

      # Tear the live session manually before pulling the network row —
      # the controller's degenerate-case handling is what this test
      # asserts, not the live-session teardown.
      stop_visitor_session(visitor.id, network.id)
      # #211 phase 3 — the visitor now has a Credential (write-through)
      # whose network_id FK is ON DELETE RESTRICT, so drop it first to
      # simulate the operator having fully removed the network binding
      # before the network row itself.
      {:ok, cred} = Grappa.Networks.Credentials.get_visitor_credential(visitor.id, network.id)
      Repo.delete!(cred)

      Repo.delete!(network)

      # #211 phase 6 — `stop_visitor_session/1` now iterates the visitor's
      # credentials (no singular network_slug lookup): with the credential
      # gone the list is empty, so there's nothing to stop — the logout
      # still 204s cleanly and W11 still purges the anon row.
      conn
      |> put_bearer(token)
      |> delete("/auth/logout")
      |> response(204)

      # W11 still applies — anon visitor row purged regardless of network state.
      assert is_nil(Repo.get(Visitor, visitor.id))
    end
  end

  # ----- mode-1 throttle helpers (S6) — module level; ExUnit forbids
  # defp inside describe. Each test gets its own source IP: the
  # throttle is per-IP, so a unique address isolates the counter from
  # the sibling describes (all on 127.0.0.1) and across reruns.
  defp with_ip(conn, d), do: %{conn | remote_ip: {10, 66, 0, d}}

  defp wrong_login(conn, user, d) do
    conn
    |> with_ip(d)
    |> post("/auth/login", %{"identifier" => "#{user.name}@x.com", "password" => "WRONG-pw"})
  end

  describe "POST /auth/login mode-1 throttle (S6, review 2026-07-19)" do
    # The counter table is a global ETS singleton; clear it so failures
    # recorded by the sibling describes can't bleed into these
    # assertions, and vice versa.
    setup do
      :ets.delete_all_objects(Grappa.RateLimit.FailureWindow.table_name())
      :ok
    end

    test "the 11th attempt is 429 too_many_attempts even with the correct password", %{
      conn: conn
    } do
      {user, password} = user_fixture_with_password()

      for _ <- 1..10 do
        assert json_response(wrong_login(conn, user, 1), 401)["error"] == "invalid_credentials"
      end

      conn =
        conn
        |> with_ip(1)
        |> post("/auth/login", %{"identifier" => "#{user.name}@x.com", "password" => password})

      assert json_response(conn, 429) == %{"error" => "too_many_attempts"}
      assert session_count() == 0
    end

    test "successful logins never advance the counter", %{conn: conn} do
      {user, password} = user_fixture_with_password()

      for _ <- 1..9, do: wrong_login(conn, user, 2)

      ok_conn =
        conn
        |> with_ip(2)
        |> post("/auth/login", %{"identifier" => "#{user.name}@x.com", "password" => password})

      assert json_response(ok_conn, 200)["token"]

      # 10th FAILURE (not 11th attempt) — still 401: the success above
      # did not count, and the limit check precedes this failure.
      assert json_response(wrong_login(conn, user, 2), 401)["error"] == "invalid_credentials"
    end

    test "a passwordless account's RIGHT password is refused without charging", %{conn: conn} do
      # #1395 made this distinction explicit: `Accounts.Login.authenticate/1`
      # answers `:passwordless` rather than `:invalid_credentials`, and only
      # the latter reaches `charge_mode1_failure/1`. Both leave as the same
      # uniform 401, so the ONLY observable difference is the counter — and
      # nothing asserted it before, which is what let the two tags look
      # interchangeable. Charging here would spend a user's own window on a
      # configuration choice they made, not on anybody's guess.
      {user, password} = user_fixture_with_password()

      user
      |> Ecto.Changeset.change(passkey_mode: :passwordless)
      |> Repo.update!()

      right_password = fn ->
        conn
        |> with_ip(6)
        |> post("/auth/login", %{"identifier" => "#{user.name}@x.com", "password" => password})
      end

      for _ <- 1..10 do
        assert json_response(right_password.(), 401)["error"] == "invalid_credentials"
      end

      # @mode1_max_failures is 10, so the 11th attempt is 429 the moment any
      # of the ten above charged the window. Still 401 means none did.
      assert json_response(right_password.(), 401)["error"] == "invalid_credentials"
    end

    test "a tripped IP doesn't affect logins from another IP", %{conn: conn} do
      {user, password} = user_fixture_with_password()

      for _ <- 1..10, do: wrong_login(conn, user, 3)
      assert json_response(wrong_login(conn, user, 3), 429)["error"] == "too_many_attempts"

      other =
        conn
        |> with_ip(4)
        |> post("/auth/login", %{"identifier" => "#{user.name}@x.com", "password" => password})

      assert json_response(other, 200)["token"]
    end

    test "crossing the limit emits :login_throttled exactly once", %{conn: conn} do
      {user, _} = user_fixture_with_password()
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.admin_events())

      for _ <- 1..10, do: wrong_login(conn, user, 5)

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: "grappa:admin:events",
                       payload: %{
                         kind: :login_throttled,
                         door: :mode1_login,
                         scope: :ip,
                         source_ip: "10.66.0.5",
                         failures: 10
                       }
                     },
                     500

      # Post-trip rejected requests must NOT re-emit (the spray would
      # flood the admin stream with its own rejections).
      _ = wrong_login(conn, user, 5)
      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :login_throttled}}, 200
    end
  end

  # The registered-visitor password gate has its own window (see
  # `Grappa.Visitors.LoginTest` for the orchestrator contract). This is the
  # wire half: without an explicit `visitor_error_response/4` clause the
  # atom falls through to the catch-all and the door answers 500 while
  # claiming to throttle. No IRC handshake anywhere below — a wrong
  # password never dials, and neither does a throttled one.
  # `:totp_login` was keyed on `{ip, user_id}` and nothing else — a key
  # STRICTER than per-IP, so one address got its ten guesses per account
  # with no bound on the total. `:passkey_recovery` already carries both
  # dimensions (fine per account, coarse per IP); this brings the second
  # factor to the same shape.
  describe "POST /auth/totp/verify per-IP aggregate cap (:totp_login)" do
    setup do
      :ets.delete_all_objects(FailureWindow.table_name())
      :ok
    end

    test "a fresh account is refused once the ADDRESS has spent the aggregate", %{conn: conn} do
      # Each account's own `{ip, user_id}` key tops out at 10, so three
      # accounts spend 30 failures from one address without any single key
      # tripping. The fourth account's FIRST attempt has a clean per-account
      # key: only the aggregate can refuse it.
      spend = fn ->
        {user, password} = user_fixture_with_password()
        secret = arm_totp(user)
        wrong = wrong_totp_code(secret, System.system_time(:second))

        pending =
          conn
          |> with_ip(9)
          |> post("/auth/login", %{"identifier" => user.name, "password" => password})
          |> json_response(202)

        for _ <- 1..10 do
          assert conn
                 |> with_ip(9)
                 |> post("/auth/totp/verify", %{
                   "challenge_token" => pending["challenge_token"],
                   "code" => wrong
                 })
                 |> json_response(401) == %{"error" => "invalid_two_factor"}
        end
      end

      for _ <- 1..3, do: spend.()

      {fresh, password} = user_fixture_with_password()
      secret = arm_totp(fresh)

      pending =
        conn
        |> with_ip(9)
        |> post("/auth/login", %{"identifier" => fresh.name, "password" => password})
        |> json_response(202)

      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))

      assert conn
             |> with_ip(9)
             |> post("/auth/totp/verify", %{
               "challenge_token" => pending["challenge_token"],
               "code" => code
             })
             |> json_response(429) == %{"error" => "too_many_attempts"}
    end

    test "another address is untouched by a spent one", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      secret = arm_totp(user)
      wrong = wrong_totp_code(secret, System.system_time(:second))

      pending_a =
        conn
        |> with_ip(11)
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      for _ <- 1..10 do
        conn
        |> with_ip(11)
        |> post("/auth/totp/verify", %{
          "challenge_token" => pending_a["challenge_token"],
          "code" => wrong
        })
      end

      # Same account, another address: the aggregate is the attacker's own
      # address, never the account's — so the real owner still gets in.
      pending_b =
        conn
        |> with_ip(12)
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      {:ok, code} = TOTP.code_at(secret, System.system_time(:second))

      assert conn
             |> with_ip(12)
             |> post("/auth/totp/verify", %{
               "challenge_token" => pending_b["challenge_token"],
               "code" => code
             })
             |> json_response(200)
             |> Map.fetch!("token")
    end

    # Both of this door's keys were silent before: the window shut and the
    # operator saw nothing. They emit the SAME event as the two doors that
    # already spoke, told apart by `door` + `scope` rather than by a count
    # the reader would have to decode against the constants.
    test "the per-account key names its own crossing", %{conn: conn} do
      {user, password} = user_fixture_with_password()
      secret = arm_totp(user)
      wrong = wrong_totp_code(secret, System.system_time(:second))
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.admin_events())

      pending =
        conn
        |> with_ip(13)
        |> post("/auth/login", %{"identifier" => user.name, "password" => password})
        |> json_response(202)

      for _ <- 1..10 do
        conn
        |> with_ip(13)
        |> post("/auth/totp/verify", %{
          "challenge_token" => pending["challenge_token"],
          "code" => wrong
        })
      end

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: "grappa:admin:events",
                       payload: %{
                         kind: :login_throttled,
                         door: :totp_login,
                         scope: :ip_account,
                         source_ip: "10.66.0.13",
                         failures: 10
                       }
                     },
                     500
    end

    test "the address ceiling names its own crossing", %{conn: conn} do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.admin_events())

      # Three accounts, ten each: no per-account key ever passes ten, so
      # only the ceiling can be the thing that crossed at thirty.
      for _ <- 1..3 do
        {user, password} = user_fixture_with_password()
        secret = arm_totp(user)
        wrong = wrong_totp_code(secret, System.system_time(:second))

        pending =
          conn
          |> with_ip(14)
          |> post("/auth/login", %{"identifier" => user.name, "password" => password})
          |> json_response(202)

        for _ <- 1..10 do
          conn
          |> with_ip(14)
          |> post("/auth/totp/verify", %{
            "challenge_token" => pending["challenge_token"],
            "code" => wrong
          })
        end
      end

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: "grappa:admin:events",
                       payload: %{
                         kind: :login_throttled,
                         door: :totp_login,
                         scope: :ip,
                         source_ip: "10.66.0.14",
                         failures: 30
                       }
                     },
                     1000
    end
  end

  # The registered-visitor password gate is the credential door with the
  # least standing under it — no KDF, no request budget, no captcha on this
  # branch. These pin the per-IP window that bounds it. No IRC handshake
  # anywhere below: a wrong password never dials, and neither does a
  # throttled one.
  describe "POST /auth/login visitor password-gate throttle" do
    setup do
      :ets.delete_all_objects(FailureWindow.table_name())

      {network, _} = setup_visitor_network(IRCServer.pick_unused_port())
      {:ok, visitor} = Visitors.find_or_provision_anon("vjt", "azzurra", "1.2.3.4")
      {:ok, _} = Visitors.commit_password(visitor.id, network.id, "s3cret")

      {:ok, network: network, visitor: visitor}
    end

    test "the 11th attempt from one IP is refused even with the CORRECT password", %{conn: conn} do
      for _ <- 1..10 do
        assert json_response(wrong_visitor_login(conn, 7), 401)["error"] == "password_mismatch"
      end

      # The correct secret, and still refused: the check precedes the whole
      # login flow, so a throttled address buys no compare and no spawn.
      # Nothing feeds a 001 here — if this were let through it would dial.
      refused =
        conn
        |> with_ip(7)
        |> post("/auth/login", %{"identifier" => "vjt", "password" => "s3cret"})

      assert json_response(refused, 429) == %{"error" => "too_many_attempts"}
    end

    test "a spent IP does not lock the visitor's OWN door from elsewhere", %{conn: conn} do
      for _ <- 1..10, do: wrong_visitor_login(conn, 13)
      assert json_response(wrong_visitor_login(conn, 13), 429)["error"] == "too_many_attempts"

      # Same nick, another address: still the credential oracle, not the
      # throttle. Nicks are enumerable, so a per-account deny would let one
      # address hold someone else's identity shut; this one cannot.
      assert json_response(wrong_visitor_login(conn, 14), 401)["error"] == "password_mismatch"
    end

    test "a passwordless login never advances the counter", %{conn: conn} do
      # cic discovers the gate by posting without a password and reading
      # `password_required` back; it is also the anon/fresh door. Charging
      # it would let a spray against registered nicks take anonymous logins
      # down with it.
      for _ <- 1..15 do
        assert conn
               |> with_ip(15)
               |> post("/auth/login", %{"identifier" => "vjt"})
               |> json_response(401) == %{"error" => "password_required"}
      end

      assert json_response(wrong_visitor_login(conn, 15), 401)["error"] == "password_mismatch"
    end

    test "crossing the limit emits :login_throttled exactly once", %{conn: conn} do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.admin_events())

      for _ <- 1..10, do: wrong_visitor_login(conn, 16)

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: "grappa:admin:events",
                       payload: %{
                         kind: :login_throttled,
                         door: :visitor_login,
                         scope: :ip,
                         source_ip: "10.66.0.16",
                         failures: 10
                       }
                     },
                     500

      _ = wrong_visitor_login(conn, 16)
      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :login_throttled}}, 200
    end
  end

  defp wrong_visitor_login(conn, d) do
    conn
    |> with_ip(d)
    |> post("/auth/login", %{"identifier" => "vjt", "password" => "WRONG-pw"})
  end
end
