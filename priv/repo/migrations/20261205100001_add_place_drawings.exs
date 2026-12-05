defmodule TravelingPoet.Repo.Migrations.AddPlaceDrawings do
  use Ecto.Migration

  # A drawing for every place on a route (Guide.PlaceDrawings). The poet
  # draws them only for a reader who opens their guide, so the app keeps when
  # that last happened; and a place the poet was already asked to draw is
  # not asked for again, drawn or not.
  def change do
    alter table(:users) do
      add :guide_seen_at, :utc_datetime
    end

    alter table(:places) do
      add :drawing_tried_at, :utc_datetime
    end
  end
end
