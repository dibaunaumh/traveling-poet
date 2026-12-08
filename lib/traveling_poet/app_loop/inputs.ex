defmodule TravelingPoet.AppLoop.Inputs do
  @moduledoc """
  A loop run's inputs built from the app, with no sprite (card-146).

  A shadow run reads its start off the sprite (`AppLoop.Shadow`): the
  trigger, the frozen context and the workspace files. A live run has no
  sprite to read, so the app builds the same things itself.

    * the system files come from the text the provisioner writes to a
      sprite (`Provisioner.workspace_files/3`) and the skills every sprite
      is seeded with;
    * the trigger is the scheduler's (`DailyJourneyScheduler.trigger_for/2`);
    * the context is left nil, so `get_poet_context` reads the live one;
    * the memory block is as it stands now.

  `compare/1` checks the first point against a real sprite. It reads the
  sprite's files and names each one whose text differs from what the app
  would build. It is read-only, for a console on prod.
  """

  alias TravelingPoet.{DailyJourneyScheduler, Poets, Provisioner}
  alias TravelingPoet.AppLoop.Memory
  alias TravelingPoet.Evals.Writing
  alias TravelingPoet.Evals.Writing.Days

  @skill "skills/travel-and-journal/SKILL.md"
  @system_files ~w(instructions.md AGENTS.md IDENTITY.md USER.md) ++ [@skill]

  def system_files, do: @system_files

  @doc """
  The inputs for a live daily run of `poet` on `date`, with the day's
  `plan` (`Poets.travel_plan/1`). `user` must be the poet's owner.
  """
  def live(user, poet, plan, date, opts \\ []) do
    files = files(user, poet)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    %{
      user: user,
      poet: poet,
      model: Provisioner.poet_model(poet),
      system: Writing.system_prompt(files, only: @system_files),
      trigger: DailyJourneyScheduler.trigger_for(poet, plan),
      entry_date: date,
      context: nil,
      day: plan.day,
      files: files,
      memory: Memory.block(poet, user, date, before: now)
    }
  end

  @doc "Every file a poet may `read`: the seeded skills and its standing files."
  def files(user, poet) do
    skills =
      Map.new(Provisioner.skill_files(), fn {path, text} -> {"skills/" <> path, text} end)

    Map.merge(skills, Provisioner.workspace_files(user.agent_name || "poet", user, poet))
  end

  @doc """
  The sprite's system files against the app's: `{:ok, %{same: [path],
  differ: [path], missing: [path]}}` or `{:error, reason}`. `missing` is a
  file the app builds that the sprite does not have.
  """
  def compare(poet_id) when is_integer(poet_id) do
    poet = Poets.get_poet(poet_id) |> TravelingPoet.Repo.preload(:user)
    user = poet.user

    with {:ok, %{"files" => sprite}} <-
           Days.read_sprite(user.sprite_name || Provisioner.default_sprite_name(user.id)) do
      app = files(user, poet)

      {:ok,
       Enum.reduce(@system_files, %{same: [], differ: [], missing: []}, fn path, acc ->
         case {Map.get(sprite, path), Map.get(app, path)} do
           {nil, _} -> Map.update!(acc, :missing, &[path | &1])
           {text, text} -> Map.update!(acc, :same, &[path | &1])
           {a, b} when is_binary(a) and is_binary(b) -> differs(acc, path, a, b)
         end
       end)}
    end
  end

  # Trailing whitespace and line endings are the shell's, not a difference.
  defp differs(acc, path, a, b) do
    if normalize(a) == normalize(b),
      do: Map.update!(acc, :same, &[path | &1]),
      else: Map.update!(acc, :differ, &[path | &1])
  end

  defp normalize(text), do: text |> String.replace("\r\n", "\n") |> String.trim()
end
