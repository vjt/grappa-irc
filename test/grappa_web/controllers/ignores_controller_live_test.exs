defmodule GrappaWeb.IgnoresControllerLiveTest do
  @moduledoc """
  Live-session slice of the `/ignore` controller (issue 2755).

  The stored list is merged inside one write transaction, so two requests at
  once both land in it. The delivery filter runs on the session's own copy,
  and that copy is refreshed AFTER the commit, in an order the database says
  nothing about: the request that committed first can reach the session last.

  `async: false` — Session uses singleton supervisors + Registry (same
  rationale as `GrappaWeb.NotifyControllerLiveTest`).
  """
  use GrappaWeb.ConnCase, async: false

  import Grappa.AuthFixtures

  alias Grappa.{IRCServer, UserSettings}

  @handler_id {__MODULE__, :pause_after_commit}

  # Reached only if the second request cannot run in the gap, which fails the
  # test: generous, so a slow box does not read as that.
  @peer_grace_ms 5_000

  setup %{conn: conn} do
    {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
    {user, session} = user_and_session()

    {network, _} =
      network_with_server(port: port, slug: "ignores-live-#{System.unique_integer([:positive])}")

    _ = credential_fixture(user, network, %{})
    pid = start_session_for(user, network)
    :ok = IRCServer.await_handshake(server, 1_000)

    {:ok,
     conn: put_bearer(conn, session.id),
     peer_conn: put_bearer(build_conn(), session.id),
     path: "/networks/#{network.slug}/ignores",
     subject: {:user, user.id},
     slug: network.slug,
     pid: pid}
  end

  # Suspends the calling process right after its next COMMIT and runs
  # `peer_request` whole in that gap. `:telemetry` handlers run in the process
  # that issued the query, so no production code carries a test seam.
  defp run_after_own_commit(peer_request) do
    parent = self()

    peer =
      spawn(fn ->
        receive do
          :go -> send(parent, {:peer_done, peer_request.()})
        end
      end)

    Ecto.Adapters.SQL.Sandbox.allow(Grappa.Repo, parent, peer)

    :telemetry.attach(
      @handler_id,
      [:grappa, :repo, :query],
      fn _, _, meta, _ ->
        if self() == parent and meta[:query] == "commit" and Process.get(@handler_id) == nil do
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

    on_exit(fn -> :telemetry.detach(@handler_id) end)
  end

  test "two adds at once: the request that syncs last does not put its older list in the live filter", %{
    conn: conn,
    peer_conn: peer_conn,
    path: path,
    subject: subject,
    slug: slug,
    pid: pid
  } do
    run_after_own_commit(fn -> post(peer_conn, path, %{"mask" => "second"}).status end)

    assert json_response(post(conn, path, %{"mask" => "first"}), 201)["masks"] == ["first!*@*"]
    # Already in the mailbox: the second request ran whole inside the gap.
    assert_received {:peer_done, 201}

    both = ["second!*@*", "first!*@*"]
    assert Enum.map(UserSettings.get_ignores(subject, slug), & &1.mask) == both
    assert Enum.map(:sys.get_state(pid).ignores, & &1.mask.source) == both
  end
end
