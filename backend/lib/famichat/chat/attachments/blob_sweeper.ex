defmodule Famichat.Chat.BlobSweeper do
  @moduledoc """
  Runs `Famichat.Chat.Blobs.sweep/1` every hour: a blob that no log entry
  names after 24 hours is deleted (ATT-04, rule SweepLoose of
  verification/blobs/tla/Blobs.tla). Blobs that an entry names are erased
  with the entry, by the database, not here.
  """

  use GenServer

  alias Famichat.Chat.Blobs

  require Logger

  @sweep_interval :timer.hours(1)

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    count = Blobs.sweep()

    if count > 0,
      do: Logger.info("[BlobSweeper] Deleted #{count} loose blob(s)")

    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval)
  end
end
