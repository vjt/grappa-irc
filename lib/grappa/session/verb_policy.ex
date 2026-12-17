defmodule Grappa.Session.VerbPolicy do
  @moduledoc """
  Issue 2728 — every request `Grappa.Session.Server` answers says, in one
  table, what it may do before the link is ready. "Ready" is the last phase
  of the server's `link_phase/1` (`:no_client | :unregistered | :deferring |
  :ready`, issue 2744): registered, and the join plan has fired.

  The table is the server's `@verb_policy` attribute, `%{tag => policy}`,
  where the tag is the request's atom, or the first element of its tuple.
  This module checks it at compile time (`@before_compile`) against the
  `handle_call/3` and `handle_cast/2` clauses the module actually defines,
  in both directions: a clause whose tag the table does not classify, and a
  table entry no clause answers, are each a compile error. So a new verb is
  RED until someone decides its policy, the way `WindowState`'s class table
  and cic's `Record<WindowState, …>` make a new state RED — there is no
  default bucket to fall into.

  A clause whose first argument is a bare variable carries no tag, so the
  two directions above cannot see it: `handle_call(r, _, s) when elem(r, 0)
  == :send_foo` would answer a verb the table never classified. So the
  untagged heads are counted too, and the only one allowed is the
  registration gate itself — exactly one `handle_call/3`, no `handle_cast/2`.

  The policies (`t:t/0`) are the verb's SHAPE relative to those phases.
  `:needs_registered` and `:desired_state` draw their line at 001, so
  `:deferring` (registered, the join plan still waiting for the `+r`) is
  already like `:ready` for them. `:held` and `:local_first` reach past 001,
  into `:deferring`. `:local` draws none:

    * `:needs_registered` — writes a line, and there is nothing worth doing
      without it. Refused with `{:error, :not_registered}` until 001, before
      any row, accumulator or credential is touched.
    * `:held` — writes a line the session keeps until it can be written
      (JOIN: queued before 001 and into the #347 +r defer, fired with the
      join plan or at the door's own ceiling — issue 2744).
    * `:local_first` — a local half that always runs, and a wire half only
      for a channel the ircd can have us in (PART: once the join plan has
      fired, or inside the +r defer for a channel already joined or whose
      JOIN is on the wire — issue 2744).
    * `:desired_state` — records what the operator wants now; the 001
      reconcile carries it upstream (away, the notify list).
    * `:local` — writes nothing upstream.

  Only `:needs_registered` is read by code, in the gate head. The other four
  exist so the choice is made and written down per verb: what a verb in them
  does before `:ready` lives in its own clause.
  """

  @typedoc "What a `Session.Server` request may do before the link is `:ready` (`link_phase/1`)."
  @type t :: :needs_registered | :held | :local_first | :desired_state | :local

  @policies [:needs_registered, :held, :local_first, :desired_state, :local]

  @doc false
  defmacro __before_compile__(env) do
    table = Module.get_attribute(env.module, :verb_policy)

    calls = tags(env.module, {:handle_call, 3})
    casts = tags(env.module, {:handle_cast, 2})
    handled = (calls ++ casts) |> Enum.reject(&is_nil/1) |> MapSet.new()
    untagged = [handle_call: Enum.count(calls, &is_nil/1), handle_cast: Enum.count(casts, &is_nil/1)]

    classified = MapSet.new(Map.keys(table))
    bad_policies = for {tag, policy} <- table, policy not in @policies, do: {tag, policy}

    problems =
      Enum.reject(
        [
          unclassified: MapSet.to_list(MapSet.difference(handled, classified)),
          unanswered: MapSet.to_list(MapSet.difference(classified, handled)),
          unknown_policy: bad_policies,
          untagged_heads: if(untagged == [handle_call: 1, handle_cast: 0], do: [], else: untagged)
        ],
        fn {_, list} -> list == [] end
      )

    if problems != [] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "#{inspect(env.module)} @verb_policy does not match its handle_call/handle_cast " <>
            "clauses (issue 2728): #{inspect(problems)}. Classify every request tag as one of " <>
            "#{inspect(@policies)}, drop entries no clause answers, and give every clause but " <>
            "the one handle_call gate a literal request tag."
    end

    nil
  end

  # One entry per clause, in order: its tag, or nil for a head that has none.
  defp tags(module, name_arity) do
    case Module.get_definition(module, name_arity) do
      {:v1, _, _, clauses} -> for {_, [request | _], _, _} <- clauses, do: tag(request)
      nil -> []
    end
  end

  # The request's tag from a clause's first-argument pattern. A bare variable
  # (the gate head's `request`) carries none.
  defp tag({:=, _, [left, right]}), do: tag(left) || tag(right)
  defp tag({:{}, _, [head | _]}) when is_atom(head), do: head
  defp tag({head, _}) when is_atom(head), do: head
  defp tag(atom) when is_atom(atom), do: atom
  defp tag(_), do: nil
end
