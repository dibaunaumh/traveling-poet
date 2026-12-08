defmodule TravelingPoet.Books.Pdf.RenderSprite do
  @moduledoc """
  Which sprite prints a book PDF.

  A PDF used to print on the reader's own poet sprite, the one machine
  that already had headless Chrome room. Nothing in a render needs that
  sprite. The job is a signed link to the book page plus a presigned upload
  URL, with no agent and nothing of the poet's. A poet that writes in the
  app loop (dec-024) has no sprite, and its reader would have lost the PDF
  and the Drive export with it (card-144).

  So with `BOOK_RENDER_SPRITE` set, every PDF prints on that one shared
  sprite, owned by the app and created on first use. Renders work in
  separate directories (`SpriteRunner.work_dir/1`), so two can run at once.
  Unset, the reader's own sprite prints it, as before.
  """

  require Logger

  alias TravelingPoet.Accounts.User

  @doc "The sprite that prints this reader's PDF, or nil when there is none."
  def name(%User{} = user) do
    case shared() do
      nil -> if user.sprite_provisioned, do: user.sprite_name
      name -> name
    end
  end

  @doc "The shared render sprite's name, when one is configured."
  def shared do
    case Application.get_env(:traveling_poet, :book_render_sprite) do
      name when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end

  @doc """
  Creates the shared sprite when it does not exist yet. A reader's own
  sprite is the provisioner's, and is left alone. Headless Chrome is
  installed by the first render (`render-book.mjs`).
  """
  def ensure(name) do
    if name == shared() do
      case client().get_sprite(name) do
        {:ok, _} ->
          :ok

        _ ->
          Logger.info("Books: creating the shared render sprite #{name}")

          case client().create_sprite(name) do
            {:ok, _} -> :ok
            {:error, reason} -> {:error, {:render_sprite, reason}}
          end
      end
    else
      :ok
    end
  end

  defp client,
    do: Application.get_env(:traveling_poet, :sprites_client, TravelingPoet.SpritesClient)
end
