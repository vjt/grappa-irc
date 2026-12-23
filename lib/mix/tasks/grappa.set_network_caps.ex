defmodule Mix.Tasks.Grappa.SetNetworkCaps do
  @shortdoc "Sets / clears admission caps on a network: --network --max-visitor-sessions [N] --max-user-sessions [N] --max-per-ip [N] --clear-max-visitor-sessions --clear-max-user-sessions --clear-max-per-ip"

  @moduledoc """
  Operator-side admission-cap binding. Updates
  `max_concurrent_visitor_sessions`, `max_concurrent_user_sessions`,
  and/or `max_per_ip` on a network row.

  ## Usage

      scripts/mix.sh grappa.set_network_caps \\
        --network azzurra \\
        --max-visitor-sessions 3 \\
        --max-user-sessions 3 \\
        --max-per-ip 1

  At least one of `--max-visitor-sessions`, `--max-user-sessions`,
  `--max-per-ip`, `--clear-max-visitor-sessions`,
  `--clear-max-user-sessions`, or `--clear-max-per-ip` is
  required. Pass only the flag(s) you want to change — the
  unsupplied cap stays at its current value.

  ## Three-valued cap contract (decision F, B5.3)

    * `--max-visitor-sessions N` / `--max-user-sessions N` /
      `--max-per-ip N` with `N >= 0` sets the cap. `N == 0` is a
      degenerate lock-down (allow none).
    * `--clear-max-visitor-sessions` / `--clear-max-user-sessions` /
      `--clear-max-per-ip` clears the cap (the column becomes
      `NULL`, meaning "unlimited").
    * `--max-*` and `--clear-max-*` for the same cap are mutually
      exclusive — passing both raises `Mix.Error`.

  ## In production

  This Mix task works against any DB the container can reach. Run it
  inside the prod container via `scripts/mix.sh grappa.set_network_caps
  --network azzurra --max-visitor-sessions 3 --max-user-sessions 3
  --max-per-ip 1`, or live-mutate via IEx (`scripts/iex.sh`) calling
  `Grappa.Networks.update_network_settings/2` directly. Both paths route
  through the same fn so the validation contract is single-sourced.
  """
  use Boundary,
    top_level?: true,
    deps: [
      Grappa.Networks,
      Mix.Tasks.Grappa.Boot,
      Mix.Tasks.Grappa.OptionParsing,
      Mix.Tasks.Grappa.Output
    ]

  use Mix.Task

  alias Grappa.Networks
  alias Mix.Tasks.Grappa.{Boot, OptionParsing, Output}

  @switches [
    network: :string,
    max_visitor_sessions: :integer,
    max_user_sessions: :integer,
    max_per_ip: :integer,
    clear_max_visitor_sessions: :boolean,
    clear_max_user_sessions: :boolean,
    clear_max_per_ip: :boolean
  ]

  @required []

  @impl Mix.Task
  def run(args) do
    opts = OptionParsing.parse!(args, @switches, @required)

    validate_mutual_exclusion!(opts)
    attrs = build_attrs(opts)
    validate_non_empty!(attrs)
    slug = fetch_slug!(opts)

    Boot.start_app_silent()

    network = fetch_network!(slug)

    case Networks.update_network_settings(network, attrs) do
      {:ok, updated} ->
        IO.puts(
          "set caps on #{updated.slug}: " <>
            "max_concurrent_visitor_sessions=#{inspect(updated.max_concurrent_visitor_sessions)} " <>
            "max_concurrent_user_sessions=#{inspect(updated.max_concurrent_user_sessions)} " <>
            "max_per_ip=#{inspect(updated.max_per_ip)}"
        )

      {:error, :db_unavailable} ->
        Mix.raise("caps of #{slug}: the database is busy, try again")

      {:error, cs} ->
        Output.halt_changeset("setting network caps", cs)
    end
  end

  defp validate_mutual_exclusion!(opts) do
    if opts[:max_visitor_sessions] && opts[:clear_max_visitor_sessions] do
      Mix.raise("--clear-max-visitor-sessions and --max-visitor-sessions are mutually exclusive")
    end

    if opts[:max_user_sessions] && opts[:clear_max_user_sessions] do
      Mix.raise("--clear-max-user-sessions and --max-user-sessions are mutually exclusive")
    end

    if opts[:max_per_ip] && opts[:clear_max_per_ip] do
      Mix.raise("--clear-max-per-ip and --max-per-ip are mutually exclusive")
    end
  end

  defp validate_non_empty!(attrs) when map_size(attrs) > 0, do: :ok

  defp validate_non_empty!(_) do
    Mix.raise(
      "no changes specified — pass at least one of --max-visitor-sessions, --max-user-sessions, --max-per-ip, --clear-max-visitor-sessions, --clear-max-user-sessions, --clear-max-per-ip"
    )
  end

  defp fetch_slug!(opts) do
    Keyword.get(opts, :network) || Mix.raise("--network <slug> is required")
  end

  defp fetch_network!(slug) do
    case Networks.get_network_by_slug(slug) do
      {:ok, net} -> net
      {:error, :not_found} -> Mix.raise("network #{inspect(slug)} not found")
    end
  end

  defp build_attrs(opts) do
    %{}
    |> maybe_put(:max_concurrent_visitor_sessions, opts[:max_visitor_sessions])
    |> maybe_put_clear(:max_concurrent_visitor_sessions, opts[:clear_max_visitor_sessions])
    |> maybe_put(:max_concurrent_user_sessions, opts[:max_user_sessions])
    |> maybe_put_clear(:max_concurrent_user_sessions, opts[:clear_max_user_sessions])
    |> maybe_put(:max_per_ip, opts[:max_per_ip])
    |> maybe_put_clear(:max_per_ip, opts[:clear_max_per_ip])
  end

  defp maybe_put(map, _, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_clear(map, _, nil), do: map
  defp maybe_put_clear(map, _, false), do: map
  defp maybe_put_clear(map, key, true), do: Map.put(map, key, nil)
end
