defmodule TravelingPoet.AppLoop.Run do
  @moduledoc """
  One run of the app-side poet loop: a shadow run (`AppLoop.Shadow`) or a
  live one (`AppLoop.Live`), told apart by `mode`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias TravelingPoet.AppLoop.Draft

  schema "app_loop_runs" do
    belongs_to :poet, TravelingPoet.Poets.Poet

    field :entry_date, :date
    # shadow | live
    field :mode, :string, default: "shadow"
    field :model, :string
    # published | unpublished | error | limit | no_input | crashed
    field :status, :string
    field :error, :string
    # title, teaser, sections, places, finds, quiz, media, actions
    field :page, :map
    # %{"items" => [%{"tool", "status", "ms", "error"}], "version" => n, "nudges" => n}
    field :steps, :map
    field :model_calls, :integer, default: 0
    field :tool_calls, :integer, default: 0
    field :malformed_calls, :integer, default: 0
    field :tool_errors, :integer, default: 0
    field :tokens_in, :integer, default: 0
    field :tokens_out, :integer, default: 0
    field :cost, :float
    field :ms, :integer
    field :final_text, :string
    field :trigger, :string
    # the memory block the run started from (AppLoop.Memory)
    field :memory, :string

    timestamps(type: :utc_datetime)
  end

  @fields ~w(poet_id entry_date mode model status error page steps model_calls tool_calls
             malformed_calls tool_errors tokens_in tokens_out cost ms final_text trigger
             memory)a

  def changeset(run, attrs) do
    run
    |> cast(attrs, @fields)
    |> validate_required([:poet_id, :entry_date, :status])
  end

  @doc """
  Stores one finished run (`Runner.run/2`'s summary) for `poet_id` and
  `date`. `extra` goes into `steps` beside the items (the loop's version).
  """
  def record(poet_id, date, mode, inputs, result, extra \\ %{}) do
    %__MODULE__{}
    |> changeset(%{
      poet_id: poet_id,
      entry_date: date,
      mode: mode,
      model: inputs.model,
      status: result.status,
      error: result.error && to_string(result.error),
      page: if(mode == "shadow", do: page(result.draft)),
      steps: Map.merge(%{"items" => result.steps, "nudges" => result.nudges}, extra),
      model_calls: result.model_calls,
      tool_calls: result.tool_calls,
      malformed_calls: result.malformed_calls,
      tool_errors: result.tool_errors,
      tokens_in: result.tokens_in,
      tokens_out: result.tokens_out,
      cost: result.cost * 1.0,
      ms: result.ms,
      final_text: result.final_text,
      trigger: inputs.trigger,
      memory: inputs[:memory]
    })
    |> TravelingPoet.Repo.insert()
  end

  # A shadow page lives only in its draft; a live page is in the journal.
  defp page(%Draft{} = d) do
    entry = d.entry || %{}

    %{
      "title" => entry["title"],
      "teaser" => entry["teaser"],
      "entry" => entry,
      "sections" => d.sections,
      "places" => d.places,
      "finds" => d.finds,
      "quiz" => d.quiz,
      "stay_areas" => d.stay_areas,
      "media" => d.media,
      "actions" => d.actions,
      "published" => Draft.published?(d)
    }
  end
end
