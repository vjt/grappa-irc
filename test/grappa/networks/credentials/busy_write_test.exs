defmodule Grappa.Networks.Credentials.BusyWriteTest do
  @moduledoc """
  Issue 2775 — the writes of a credential and of a network that a person
  reaches with a click, when the database stays busy for the whole retry
  budget: `{:error, :db_unavailable}` (a 503), nothing written, and the same
  call lands once the database is free.
  """
  use Grappa.DataCase, async: false

  import Grappa.AuthFixtures

  alias Grappa.{Networks, Repo, ServerSettings, UploadFixtures}
  alias Grappa.Networks.{Credential, Credentials, Network}
  alias Grappa.Repo.BusyRetry

  setup do
    {user, network, credential} = user_with_credential(6667, %{})
    %{user: user, network: network, credential: credential}
  end

  defp while_busy(fun) do
    :ok = BusyRetry.inject_transient_faults(10_000)
    fun.()
  after
    BusyRetry.inject_transient_faults(0)
  end

  defp set_avatar(credential) do
    Credentials.set_avatar(
      credential,
      UploadFixtures.bytes(:gps_png),
      "image/png",
      ServerSettings.upload_caps()
    )
  end

  for {name, write} <- [
        update_credential: quote(do: &Credentials.update_credential(&1.user, &1.network, %{nick: "busy-new"})),
        update_credential_identity:
          quote(do: &Credentials.update_credential_identity(&1.credential, %{realname: "Busy"})),
        update_credential_profile:
          quote(do: &Credentials.update_credential_profile(&1.credential, %{profile_location: "Busy"})),
        update_kick_rejoin: quote(do: &Credentials.update_kick_rejoin(&1.credential, %{kick_rejoin: true})),
        update_credential_keep_nick:
          quote(do: &Credentials.update_credential_keep_nick(&1.credential, %{keep_nick: true})),
        set_avatar: quote(do: &set_avatar(&1.credential)),
        update_credential_password: quote(do: &Credentials.update_credential_password(&1.credential, "s3cret-enough")),
        update_perform_list: quote(do: &Credentials.update_perform_list(&1.credential, %{perform_list: "MODE x"})),
        update_server_pass: quote(do: &Credentials.update_server_pass(&1.credential, %{server_pass: "gate"}))
      ] do
    test "#{name}: the error, the row untouched, then the same call lands", ctx do
      write = unquote(write)
      before = Repo.reload!(ctx.credential)

      assert {:error, :db_unavailable} = while_busy(fn -> write.(ctx) end)
      assert Repo.reload!(ctx.credential) == before

      assert {:ok, %Credential{}} = write.(ctx)
      refute Repo.reload!(ctx.credential) == before
    end
  end

  test "clear_avatar: the error, the avatar still linked, then the same call lands", ctx do
    {:ok, credential} = set_avatar(ctx.credential)

    assert {:error, :db_unavailable} = while_busy(fn -> Credentials.clear_avatar(credential) end)
    assert Repo.reload!(credential).avatar_upload_id == credential.avatar_upload_id

    assert {:ok, %Credential{avatar_upload_id: nil}} = Credentials.clear_avatar(credential)
  end

  test "bind_credential: the error, no binding, then the same call lands", ctx do
    other = user_fixture()
    bind = fn -> Credentials.bind_credential(other, ctx.network, %{nick: "busy", auth_method: :none}) end

    assert {:error, :db_unavailable} = while_busy(bind)
    assert {:error, :not_found} = Credentials.get_credential(other, ctx.network)
    assert {:ok, %Credential{}} = bind.()
  end

  test "create_network: the error, no network, then the same call lands" do
    slug = "busy-#{System.unique_integer([:positive])}"

    assert {:error, :db_unavailable} = while_busy(fn -> Networks.create_network(%{slug: slug}) end)
    assert {:error, :not_found} = Networks.get_network_by_slug(slug)
    assert {:ok, %Network{}} = Networks.create_network(%{slug: slug})
  end

  test "update_network_settings: the error, the old cap, then the same call lands", ctx do
    edit = fn -> Networks.update_network_settings(ctx.network, %{max_per_ip: 7}) end

    assert {:error, :db_unavailable} = while_busy(edit)
    assert Repo.reload!(ctx.network).max_per_ip == ctx.network.max_per_ip
    assert {:ok, %Network{max_per_ip: 7}} = edit.()
  end
end
