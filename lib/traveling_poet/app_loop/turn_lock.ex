defmodule TravelingPoet.AppLoop.TurnLock do
  @moduledoc """
  One turn at a time per poet.

  On a sprite, OpenClaw runs a poet's turns one after another: a chat
  message sent while the daily page is being written waits for it. The
  app loop has no gateway to do that, so two turns could otherwise write
  the same page at once (a revision and the daily run), or answer the
  reader from a page half written. `run/2` holds a lock named for the
  poet while a turn runs; a second turn waits for it, as on a sprite.

  The lock belongs to the process running the turn and goes with it, so a
  crashed turn never leaves the poet locked. The app runs on one node.
  """

  @doc "Runs `fun` once no other turn of this poet is running."
  def run(poet_id, fun) when is_function(fun, 0) do
    :global.trans({{__MODULE__, poet_id}, self()}, fun, [node()], :infinity)
  end
end
