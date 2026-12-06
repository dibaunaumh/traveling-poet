defmodule TravelingPoet.Guide.Place do
  @moduledoc """
  A concrete, named place the poet found and would send its companion to.

  The rating is the POET's own, 1-5, and the UI is required to render it
  attributed ("Wren's pick"). It is not a review score and must never be shown
  as one -- hence the field name.
  """

  use Gettext, backend: TravelingPoetWeb.Gettext

  use Ecto.Schema
  import Ecto.Changeset

  @categories ~w(restaurant cafe viewpoint attraction event landmark shop)
  # Kinds a place row may be instead of a plain place (Spaces.Item kinds).
  @kinds ~w(artwork dish person)
  @geocode_statuses ~w(pending ok failed)

  schema "places" do
    field :entry_date, :date
    field :name, :string
    field :category, :string
    field :blurb, :string
    field :address, :string
    field :lat, :float
    field :lng, :float
    field :geocode_status, :string, default: "pending"
    field :poet_rating, :integer
    field :source_url, :string
    field :media_id, :id
    # Events only: what the entry said about when it runs.
    field :starts_on, :date
    field :ends_on, :date
    # As the page the poet read states them (card-91); nil when it did not.
    field :hours, :string
    # A tasting menu, a tiny room: reserve before going.
    field :book_ahead, :boolean, default: false
    # Spaces phase 2: what the thing is when it is not a place or an event
    # (an artwork in a park, a dish at a restaurant, a maker to visit), and
    # for a historic place the period it speaks of, as a page states it.
    field :kind, :string
    field :era, :string
    field :position, :integer, default: 0
    field :source, :string, default: "agent"
    # Guide.PlaceTopics: set by the app's classifier, never by the poet, so
    # they are cast only by topics_changeset/2.
    field :topic, :string
    field :second_topic, :string
    field :place_type, :string
    field :topics_classified_at, :utc_datetime
    # when the poet was asked to draw it (Guide.PlaceDrawings): once only
    field :drawing_tried_at, :utc_datetime

    belongs_to :poet, TravelingPoet.Poets.Poet
    belongs_to :journal_entry, TravelingPoet.Journal.Entry
    belongs_to :path_point, TravelingPoet.Poets.PathPoint
    # The shared item this row is a visit of (Spaces, kb-002); set by
    # Spaces.Ingest after the write, never cast from the poet's attrs.
    belongs_to :item, TravelingPoet.Spaces.Item

    timestamps()
  end

  def categories, do: @categories
  def kinds, do: @kinds

  @doc """
  Which filter chip a category falls under. One function so the chips, the map
  pins and the counts can never disagree.
  """
  def group_for(category) when category in ~w(restaurant cafe), do: "food"
  def group_for("event"), do: "events"
  def group_for(_), do: "sights"

  @doc """
  Coerces whatever the model sent into a known category. An unrecognised value
  becomes "attraction" rather than failing the write -- same posture as
  maybe_attach_prompt/2 in JournalApiController: a fumbled field must never
  cost the poet the rest of its list.
  """
  def normalize_category(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()
    if normalized in @categories, do: normalized, else: "attraction"
  end

  def normalize_category(_), do: "attraction"

  @doc """
  Has this event finished, as of `today`?

  Only ever true for a place with an `ends_on`, so a venue is never "ended".
  """
  def ended?(%__MODULE__{ends_on: nil}, _today), do: false
  def ended?(%__MODULE__{ends_on: ends_on}, today), do: Date.compare(ends_on, today) == :lt

  @doc "A human date range, or nil when the entry gave no dates."
  def date_range(%__MODULE__{starts_on: nil, ends_on: nil}), do: nil

  def date_range(%__MODULE__{starts_on: nil, ends_on: ends_on}),
    do: dgettext("guide", "until %{date}", date: fmt(ends_on))

  def date_range(%__MODULE__{starts_on: starts_on, ends_on: nil}),
    do: dgettext("guide", "from %{date}", date: fmt(starts_on))

  def date_range(%__MODULE__{starts_on: same, ends_on: same}), do: fmt(same)

  def date_range(%__MODULE__{starts_on: starts_on, ends_on: ends_on}),
    do: fmt(starts_on) <> " – " <> fmt(ends_on)

  defp fmt(date), do: TravelingPoet.Locale.format_date(date, :short)

  @doc "Is this place placeable on the map?"
  def mapped?(%__MODULE__{lat: lat, lng: lng}), do: is_number(lat) and is_number(lng)

  @doc false
  def changeset(place, attrs) do
    place
    |> cast(attrs, [
      :poet_id,
      :journal_entry_id,
      :path_point_id,
      :entry_date,
      :name,
      :category,
      :blurb,
      :address,
      :lat,
      :lng,
      :geocode_status,
      :poet_rating,
      :source_url,
      :media_id,
      :position,
      :source,
      :starts_on,
      :ends_on,
      :hours,
      :book_ahead,
      :kind,
      :era
    ])
    |> update_change(:category, &normalize_category/1)
    |> update_change(:kind, &normalize_kind/1)
    |> update_change(:era, &short_line/1)
    |> update_change(:name, &String.trim/1)
    |> update_change(:blurb, &TravelingPoet.Journal.Blank.clean/1)
    |> update_change(:hours, &short_hours/1)
    |> validate_required([:poet_id, :journal_entry_id, :entry_date, :name, :category, :position])
    |> validate_inclusion(:category, @categories)
    |> validate_inclusion(:geocode_status, @geocode_statuses)
    |> validate_number(:poet_rating, greater_than_or_equal_to: 1, less_than_or_equal_to: 5)
    |> validate_number(:lat, greater_than_or_equal_to: -90, less_than_or_equal_to: 90)
    |> validate_number(:lng, greater_than_or_equal_to: -180, less_than_or_equal_to: 180)
    |> unique_constraint([:journal_entry_id, :name])
  end

  # An unknown kind is just a place; the rest of the row is still good.
  defp normalize_kind(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()
    if normalized in @kinds, do: normalized, else: nil
  end

  defp normalize_kind(_), do: nil

  defp short_line(nil), do: nil

  defp short_line(text) when is_binary(text) do
    case text |> String.split() |> Enum.join(" ") |> String.slice(0, 80) do
      "" -> nil
      line -> line
    end
  end

  defp short_line(_), do: nil

  # Hours as the page put them, kept to one line a card can show.
  defp short_hours(nil), do: nil

  defp short_hours(text) do
    case text |> String.split() |> Enum.join(" ") |> String.slice(0, 120) do
      "" -> nil
      line -> line
    end
  end

  @topic_fields [:topic, :second_topic, :place_type, :topics_classified_at]

  @doc "The topic fields, for carrying them across a wholesale replace."
  def topic_fields, do: @topic_fields

  @doc """
  The classifier's verdict on a place (Guide.PlaceTopics). A path not in the
  tree, or a second topic equal to the first, is dropped rather than failing
  the write: the rest of the verdict is still good.
  """
  def topics_changeset(place, attrs) do
    place
    |> cast(attrs, @topic_fields)
    |> drop_unknown(:topic)
    |> drop_unknown(:second_topic)
    |> then(fn cs ->
      if get_field(cs, :topic) == nil or get_field(cs, :second_topic) == get_field(cs, :topic),
        do: put_change(cs, :second_topic, nil),
        else: cs
    end)
    |> update_change(:place_type, &TravelingPoet.Guide.PlaceTopics.normalize_type/1)
  end

  defp drop_unknown(changeset, field) do
    case get_change(changeset, field) do
      nil ->
        changeset

      path ->
        if TravelingPoet.Guide.PlaceTopics.valid?(path),
          do: changeset,
          else: put_change(changeset, field, nil)
    end
  end
end
