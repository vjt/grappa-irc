defmodule Grappa.UserSettingsFixtures do
  @moduledoc """
  Seeds `user_settings` state that production builds one step at a time.
  """
  use Boundary, top_level?: true, deps: [Grappa.Subject, Grappa.UserSettings]

  alias Grappa.{Subject, UserSettings}

  @doc """
  Seeds the highlight watchlist of `subject` so that it reads back as
  `patterns`, in that order. There is no whole-list setter (issue 2755): the
  list is built through `UserSettings.add_highlight_pattern/2`, which prepends.
  """
  @spec seed_highlight_patterns(Subject.t(), [String.t()]) :: :ok
  def seed_highlight_patterns({_, _} = subject, patterns) when is_list(patterns) do
    patterns
    |> Enum.reverse()
    |> Enum.each(&({:ok, _} = UserSettings.add_highlight_pattern(subject, &1)))
  end
end
