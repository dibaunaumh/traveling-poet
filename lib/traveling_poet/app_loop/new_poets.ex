defmodule TravelingPoet.AppLoop.NewPoets do
  @moduledoc """
  Where a new reader's poet starts: on a sprite of its own, or in the app
  loop with no sprite built (card-155).

  A sprite takes 2 to 20 minutes to build before the first page can even
  start, and the reader watches a "Setting up the travel desk" card while
  it does. A poet in the app loop has nothing to build: it needs its
  `settings["app_loop"] = "live"` and the API token its tools call the app
  with, and its first page can start at once.

  `:app_loop_new_poets` decides who starts in the loop: "off" (the default:
  every new poet gets a sprite, as before), "admins" or "all". It only
  touches poets created after it is switched on; nobody is moved.
  """

  require Logger

  alias TravelingPoet.{Accounts, FirstEntry, Poets, Provisioner}

  @doc "Whether this reader's new poet starts in the app loop."
  def loop?(user) do
    case Application.get_env(:traveling_poet, :app_loop_new_poets, "off") do
      "all" -> true
      "admins" -> user.is_admin == true
      _ -> false
    end
  end

  @doc """
  Gets a just-created poet going: in the app loop (its first page started
  at once) when `loop?/1`, else by building its sprite in the background.
  Returns `{:loop, user}` or `{:sprite, user}`.

  `:kickoff` (tests) replaces `FirstEntry.ensure_started/2`.
  """
  def start(user, poet, opts \\ []) do
    if loop?(user), do: start_in_loop(user, poet, opts), else: start_on_sprite(user)
  end

  defp start_on_sprite(user) do
    # JournalLive picks up :sprite_provisioned
    Provisioner.provision_in_background(user)
    {:sprite, user}
  end

  defp start_in_loop(user, poet, opts) do
    kickoff = Keyword.get(opts, :kickoff, &FirstEntry.ensure_started/2)

    {:ok, user} = Accounts.ensure_agent_api_token(user)

    {:ok, poet} =
      Poets.update_poet(poet, %{
        status: "active",
        settings: Map.put(poet.settings || %{}, "app_loop", "live")
      })

    Logger.info("NewPoets: #{poet.name} (user #{user.id}) starts in the app loop, no sprite")
    kickoff.(user, poet)
    {:loop, user}
  end
end
