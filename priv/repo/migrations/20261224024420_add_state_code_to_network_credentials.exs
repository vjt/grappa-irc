defmodule Grappa.Repo.Migrations.AddStateCodeToNetworkCredentials do
  @moduledoc """
  Issue 362: `connection_state_reason` is a finished English sentence. These two
  say the same without our words, for a client that has other languages: a code,
  and what the IRC server said.

  Nullable, no backfill: a row written before keeps its English until its next
  transition. No `down` data to lose, so the change is reversible as it is.
  """
  use Ecto.Migration

  def change do
    alter table(:network_credentials) do
      add :connection_state_code, :string
      add :connection_state_detail, :string
    end
  end
end
