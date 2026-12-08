defmodule TravelingPoet.PoetTurn do
  @moduledoc """
  Where a poet's turn runs: on its sprite (`AgentSession`), or in the app
  (`AppLoop.Turn`) for a poet switched to the app loop
  (`settings["app_loop"] = "live"`, card-146).

  Every caller that used to call `AgentSession.run/3` calls `run/3` here
  instead, with the same message, options and answers. Nothing changes
  for a sprite poet.
  """

  alias TravelingPoet.{AgentSession, Poets}
  alias TravelingPoet.AppLoop.{Live, Turn}

  def run(user, message, opts \\ []) do
    case Poets.get_poet_by_user(user.id) do
      %{} = poet ->
        if Live.enabled?(poet),
          do: Turn.run(user, poet, message, opts),
          else: AgentSession.run(user, message, opts)

      nil ->
        AgentSession.run(user, message, opts)
    end
  end
end
