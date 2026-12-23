defmodule GrappaWeb.ConnectionStateBusyTest do
  @moduledoc """
  Issue 2775: `PATCH /networks/:network_id` while ANOTHER connection holds the
  SQLite write lock, at the REST door and with a real `SQLITE_BUSY`.

  ## Why this file does not `use GrappaWeb.ConnCase`

  The sandbox owner that case template opens is a transaction, and under
  `pool_size: 1` that transaction holds the write lock itself: nobody else can
  take it, so nothing can be contended. The owner here is opened with
  `sandbox: false`, so every write commits for real, and the rows are deleted
  by hand on exit.

  The other suite with a real lock (`Grappa.Repo.BusyRetryBudgetReachTest`)
  runs on a private repo, which no controller reaches.

  `async: false`: the connection, the lock and `SessionRegistry` are shared.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Grappa.AuthFixtures
  import Phoenix.ConnTest
  import Plug.Conn

  alias Ecto.Adapters.SQL.Sandbox
  alias Exqlite.Sqlite3
  alias Grappa.Accounts.User
  alias Grappa.{IRCServer, Networks, Repo, Session}
  alias Grappa.Networks.{Credential, Credentials, Network}
  alias Grappa.PubSub.Topic
  alias Grappa.Scrollback.Message

  @endpoint GrappaWeb.Endpoint

  setup do
    owner = Sandbox.start_owner!(Repo, shared: true, sandbox: false)

    # Production's topology: a busy wait well inside the retry budget. The
    # test default is 30 s, for a pool that never contends.
    Repo.query!("PRAGMA busy_timeout=50")

    {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
    {user, network, credential} = user_with_credential(port, %{autojoin_channels: []})
    bearer = session_fixture(user).id
    subject = {:user, user.id}

    on_exit(fn ->
      :ok = Session.stop_session(subject, network.id)
      Repo.query!("PRAGMA busy_timeout=30000")
      Message |> where(network_id: ^network.id) |> Repo.delete_all()
      Credential |> where(network_id: ^network.id) |> Repo.delete_all()
      Network |> where(id: ^network.id) |> Repo.delete_all()
      User |> where(id: ^user.id) |> Repo.delete_all()
      Sandbox.stop_owner(owner)
    end)

    %{user: user, network: network, credential: credential, bearer: bearer, subject: subject}
  end

  # A separate connection takes the file's write lock and keeps it.
  defp hold_write_lock do
    {:ok, holder} = Sqlite3.open(Repo.config()[:database])
    :ok = Sqlite3.execute(holder, "PRAGMA busy_timeout=2000")
    :ok = Sqlite3.execute(holder, "BEGIN IMMEDIATE")
    on_exit(fn -> Sqlite3.close(holder) end)
    holder
  end

  defp release(holder), do: :ok = Sqlite3.close(holder)

  # A lock SHORTER than the retry budget, without a clock: it goes away as
  # soon as the write under test has met it once.
  defp release_at_first_busy(holder) do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:grappa, :repo, :query],
      fn _, _, meta, _ ->
        if self() == test and match?({:error, _}, meta.result) and
             String.starts_with?(meta.query, ~s(UPDATE "network_credentials")) do
          :telemetry.detach(id)
          release(holder)
          send(test, :lock_met)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp patch_state(ctx, body) do
    build_conn()
    |> put_bearer(ctx.bearer)
    |> put_req_header("content-type", "application/json")
    |> patch("/networks/#{ctx.network.slug}", body)
  end

  defp seed(credential, changes),
    do: credential |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp park(ctx), do: seed(ctx.credential, %{connection_state: :parked, connection_state_reason: "manual"})

  defp go_live_with_away(ctx) do
    seed(ctx.credential, %{away_reason: "lunch", away_since: DateTime.utc_now()})
    start_session_for(ctx.user, ctx.network)
  end

  defp subscribe(ctx), do: :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(ctx.user.name))

  defp refute_state_change do
    refute_received %Phoenix.Socket.Broadcast{payload: %{kind: :connection_state_changed}}
  end

  describe "a write lock shorter than the retry budget" do
    test "connect rides it out: 200, row connected, session live", ctx do
      park(ctx)
      release_at_first_busy(hold_write_lock())

      conn = patch_state(ctx, %{connection_state: "connected"})

      assert json_response(conn, 200)["connection_state"] == "connected"
      assert_received :lock_met
      assert reload_credential(ctx.credential).connection_state == :connected
      assert is_pid(Session.whereis(ctx.subject, ctx.network.id))
    end

    test "disconnect rides it out: 200, row parked, no session", ctx do
      go_live_with_away(ctx)
      release_at_first_busy(hold_write_lock())

      conn = patch_state(ctx, %{connection_state: "parked", reason: "manual"})

      assert json_response(conn, 200)["connection_state"] == "parked"
      assert_received :lock_met
      assert %{connection_state: :parked, away_reason: nil} = reload_credential(ctx.credential)
      assert Session.whereis(ctx.subject, ctx.network.id) == nil
    end
  end

  describe "a write lock longer than the retry budget" do
    test "connect answers 503, leaves no session behind the parked row, and the next click works", ctx do
      park(ctx)
      holder = hold_write_lock()
      subscribe(ctx)

      conn = patch_state(ctx, %{connection_state: "connected"})

      assert json_response(conn, 503)["error"] == "db_unavailable"
      assert reload_credential(ctx.credential).connection_state == :parked
      assert Session.whereis(ctx.subject, ctx.network.id) == nil
      refute_state_change()

      release(holder)

      again = patch_state(ctx, %{connection_state: "connected"})

      assert json_response(again, 200)["connection_state"] == "connected"
      assert reload_credential(ctx.credential).connection_state == :connected
      assert is_pid(Session.whereis(ctx.subject, ctx.network.id))
    end

    test "disconnect answers 503, keeps the row and the away, and the next click works", ctx do
      go_live_with_away(ctx)
      holder = hold_write_lock()
      subscribe(ctx)

      conn = patch_state(ctx, %{connection_state: "parked", reason: "manual"})

      assert json_response(conn, 503)["error"] == "db_unavailable"

      assert %{connection_state: :connected, away_reason: "lunch"} =
               reload_credential(ctx.credential)

      assert Session.whereis(ctx.subject, ctx.network.id) == nil
      refute_state_change()

      release(holder)

      again = patch_state(ctx, %{connection_state: "parked", reason: "manual"})

      assert json_response(again, 200)["connection_state"] == "parked"

      assert %{connection_state: :parked, away_reason: nil, away_since: nil} =
               reload_credential(ctx.credential)
    end
  end

  # The answer can be an error while the row is right: the write landed and
  # only its result was lost (`:connection_closed`), or a concurrent request
  # won. What decides is what the row says.
  describe "the write failed, the row is read back" do
    test "connect answers ok and keeps the session when the row already says connected", ctx do
      stale = park(ctx)
      seed(stale, %{connection_state: :connected, connection_state_reason: nil})
      pid = start_session_for(ctx.user, ctx.network)
      _ = hold_write_lock()

      assert {:ok, %Credential{connection_state: :connected}} = Networks.connect(stale)
      assert Session.whereis(ctx.subject, ctx.network.id) == pid
    end

    test "the same state with another reason was NOT written", ctx do
      connected = Credentials.get_credential!(ctx.user, ctx.network)
      seed(connected, %{connection_state: :failing, connection_state_reason: "tls: expired"})
      _ = hold_write_lock()

      assert {:error, :db_unavailable} = Networks.mark_failing(connected, "connection refused")
      assert reload_credential(ctx.credential).connection_state_reason == "tls: expired"
    end

    test "a parked row that still carries the away was NOT disconnected", ctx do
      go_live_with_away(ctx)
      connected = Credentials.get_credential!(ctx.user, ctx.network)
      seed(connected, %{connection_state: :parked, connection_state_reason: "manual"})
      _ = hold_write_lock()

      assert {:error, :db_unavailable} = Networks.disconnect(connected, "manual")
    end
  end
end
