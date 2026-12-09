defmodule TravelingPoet.PoetTurn do
  @moduledoc """
  Where a poet's turn runs: on its sprite (`AgentSession`), or in the app
  (`AppLoop.Turn`) for a poet switched to the app loop
  (`settings["app_loop"] = "live"`, card-146).

  Every caller that used to call `AgentSession.run/3` calls `run/3` here
  instead, with the same message, options and answers. Nothing changes
  for a sprite poet.

  `ready?/2` is the one answer to "can this poet take a turn now?". Every
  caller used to ask `users.sprite_provisioned`, which a poet that only
  ever ran in the app loop never sets (card-154).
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

  @doc """
  Whether `user`'s poet can take a turn now. A sprite poet can once its
  sprite is built. A poet in the app loop needs no sprite, only the API
  token its tools call the app with (`Accounts.ensure_agent_api_token/1`).
  """
  def ready?(nil), do: false
  def ready?(user), do: ready?(user, Poets.get_poet_by_user(user.id))

  def ready?(nil, _poet), do: false
  def ready?(user, poet), do: user.sprite_provisioned == true or loop_ready?(user, poet)

  @doc "A poet in the app loop with its token: it runs with no sprite at all."
  def loop_ready?(nil, _poet), do: false

  def loop_ready?(user, %{} = poet),
    do: Live.enabled?(poet) and is_binary(user.agent_api_token)

  def loop_ready?(_user, _poet), do: false
end
