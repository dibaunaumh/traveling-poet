defmodule TravelingPoet.AppLoop.Progress do
  @moduledoc """
  What a poet's app-loop turn is doing right now, for a reader who is
  watching (card-156).

  On a sprite the reader could watch the first page being written: the
  chat panel streamed the poet's text. The loop does not stream, but it
  knows every tool call as it starts. `track/3` follows one turn; each
  call moves it to a stage a reader can picture (`stage/2`), and a change
  of stage is broadcast as `{:poet_progress, progress}` on "user:<id>".
  `{:poet_progress, nil}` says the turn is over.

  The progress lives in a Registry entry owned by the process running the
  turn, so a page opened halfway through can read it (`get/1`) and it goes
  away with the turn, however the turn ends. Nothing is stored.
  """

  @registry TravelingPoet.AppLoop.ProgressRegistry

  @stages [:settling_in, :self_portrait, :looking_around, :writing, :drawing, :publishing]

  @doc "The stages in the order a reader sees them."
  def stages, do: @stages

  @doc """
  Runs `fun` (one turn of `kind`) with its progress followed. A second turn
  for the same reader in another process is not followed; it still runs.
  """
  def track(user_id, kind, fun) do
    case Registry.register(@registry, user_id, %{kind: kind, current: nil, seen: []}) do
      {:ok, _} ->
        try do
          fun.()
        after
          Registry.unregister(@registry, user_id)
          broadcast(user_id, nil)
        end

      {:error, _} ->
        fun.()
    end
  end

  @doc "A tool call is starting in this reader's turn."
  def step(user_id, tool, args) do
    case stage(tool, args) do
      nil ->
        :ok

      stage ->
        case Registry.update_value(@registry, user_id, &advance(&1, stage)) do
          {new, old} when new != old -> broadcast(user_id, new)
          _ -> :ok
        end
    end
  end

  @doc "The turn's progress so far, or nil when no turn is running."
  def get(user_id) do
    case Registry.lookup(@registry, user_id) do
      [{_pid, progress}] -> progress
      [] -> nil
    end
  end

  @doc "Where a tool call puts the turn, or nil for a call that does not move it."
  def stage("generate_illustration", %{"kind" => "poet_avatar"}), do: :self_portrait
  def stage("generate_illustration", _args), do: :drawing
  def stage("journal_publish", _args), do: :publishing

  def stage(tool, _args)
      when tool in ~w(journal_upsert_entry journal_put_sections journal_put_quiz),
      do: :writing

  def stage(tool, _args)
      when tool in ~w(web_search web_fetch find_reference_photos journal_put_places
                      journal_put_finds journal_put_stay_areas),
      do: :looking_around

  def stage(tool, _args)
      when tool in ~w(get_poet_context read get_conversation_memory get_feedback update_location),
      do: :settling_in

  def stage(_tool, _args), do: nil

  defp advance(%{current: stage} = progress, stage), do: progress

  # `seen` keeps each stage once, at its latest visit, so the stage the poet
  # is on is always the last one. The first real loop page (card-149) went
  # back to looking around after drawing, to save its places; kept at its
  # first visit, "Looking around" showed as running above steps already
  # ticked.
  defp advance(progress, stage) do
    %{progress | current: stage, seen: List.delete(progress.seen, stage) ++ [stage]}
  end

  defp broadcast(user_id, progress) do
    Phoenix.PubSub.broadcast(TravelingPoet.PubSub, "user:#{user_id}", {:poet_progress, progress})
  end
end
