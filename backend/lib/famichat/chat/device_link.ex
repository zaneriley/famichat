defmodule Famichat.Chat.DeviceLink do
  @moduledoc """
  Short-lived, single-node rendezvous for two signed-in devices. Serializes
  competing claims. It cannot sign, enroll, or read a comparison number.
  A restart loses pending links. The direct exchange is independent.
  """
  use GenServer
  alias Famichat.Chat.Roster

  @ttl 180_000
  @limit 512

  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:famichat, :number_link, false)

  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(user) do
    if enabled?(),
      do: Phoenix.PubSub.subscribe(Famichat.PubSub, topic(user)),
      else: :ok
  end

  defp topic(user), do: "device-link:" <> user

  @spec exchange(String.t(), String.t(), map()) :: map()
  def exchange(user, device, message) do
    with true <- enabled?(),
         {:ok, current} <- Roster.active_device(user, device),
         true <- valid?(message) do
      role = if Roster.enrolled?(current), do: :trusted, else: :new
      GenServer.call(__MODULE__, {user, {role, device}, message})
    else
      _ -> %{status: :closed}
    end
  end

  defp valid?(%{"op" => op, "id" => id, "body" => body} = msg)
       when map_size(msg) == 3 and is_binary(id) and byte_size(id) == 32 and
              is_binary(body) and byte_size(body) in 1..1024 and
              op in ~w(start camera answer scanned reveal grant read cancel decline complete) do
    String.match?(id, ~r/\A[0-9a-f]{32}\z/)
  end

  defp valid?(%{"op" => "peek"} = msg), do: map_size(msg) == 1
  defp valid?(_), do: false

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @impl true
  def init(state) do
    Process.send_after(self(), :expire, 5000)
    {:ok, state}
  end

  @impl true
  def handle_info(:expire, state) do
    now = System.monotonic_time(:millisecond)
    Process.send_after(self(), :expire, 5000)

    remaining =
      Map.reject(state, fn {user, slot} ->
        expired = slot.until <= now
        if expired and Map.has_key?(slot, :new), do: notify(user)
        expired
      end)

    {:noreply, remaining}
  end

  defp notify(user),
    do:
      Phoenix.PubSub.broadcast(
        Famichat.PubSub,
        topic(user),
        :device_link_changed
      )

  @impl true
  def handle_call({user, actor, msg}, _from, state) do
    now = System.monotonic_time(:millisecond)

    slot = current(state[user], now)
    result = step(slot, actor, msg)
    reply(result, user, state, now)
  end

  defp current(%{until: deadline} = slot, now) when deadline > now, do: slot
  defp current(_, now), do: %{until: now + @ttl, seen: []}

  defp reply({:write, next}, user, state, now)
       when map_size(state) < @limit or is_map_key(state, user) do
    notify(user)

    {:reply, %{status: :ok},
     Map.put(state, user, Map.put_new(next, :until, now + @ttl))}
  end

  defp reply({:read, data}, _, state, _), do: {:reply, data, state}
  defp reply(_, _, state, _), do: {:reply, %{status: :closed}, state}

  # Only the exact attempt can advance. A cancellation leaves a tombstone
  # so an old start cannot resurrect a declined comparison.
  defp step(%{new: _}, {:new, _}, %{"op" => "start"}),
    do: {:read, %{status: :occupied}}

  defp step(%{id: id} = slot, actor, %{"op" => op, "id" => id, "body" => body}),
    do: advance(slot, actor, op, body)

  defp step(%{id: _}, _, %{"id" => _}), do: :closed

  defp step(%{trusted: nil} = slot, {:trusted, _}, %{"op" => "peek"}) do
    {:read,
     %{
       status: :pending,
       id: slot.id,
       commitment: slot.commitment,
       camera: slot.camera
     }}
  end

  defp step(%{seen: seen, until: deadline}, {:new, _}, %{"op" => "start"})
       when length(seen) >= 6 do
    {:read,
     %{
       status: :limited,
       retry_ms: max(1, deadline - System.monotonic_time(:millisecond))
     }}
  end

  defp step(slot, {:new, device}, %{
         "op" => "start",
         "id" => id,
         "body" => commitment
       })
       when byte_size(commitment) == 44 do
    if id in slot.seen do
      :closed
    else
      {:write,
       %{
         id: id,
         new: device,
         commitment: commitment,
         camera: false,
         trusted: nil,
         answer: nil,
         reveal: nil,
         grant: nil,
         seen: [id | slot.seen]
       }}
    end
  end

  defp step(_, _, _), do: :closed

  defp advance(
         %{new: device, grant: grant} = slot,
         {:trusted, device},
         "complete",
         _
       )
       when is_binary(grant), do: close(slot)

  defp advance(%{trusted: nil} = slot, {:trusted, _}, "decline", _),
    do: close(slot)

  defp advance(%{new: device} = slot, {:new, device}, "cancel", _),
    do: close(slot)

  defp advance(%{trusted: device} = slot, {:trusted, device}, "cancel", _),
    do: close(slot)

  defp advance(%{new: device} = slot, {:new, device}, op, body),
    do: join(slot, op, body)

  defp advance(slot, {:trusted, device}, op, body),
    do: review(slot, device, op, body)

  defp advance(_, _, _, _), do: :closed

  defp close(slot), do: {:write, Map.take(slot, [:seen, :until])}

  # A pending request may switch to a private scan once and only before
  # anyone claims it. Going back to numbers requires a fresh attempt.
  defp join(%{trusted: nil, camera: false} = slot, "camera", "-"),
    do: {:write, %{slot | camera: true}}

  defp join(slot, "read", _),
    do: {:read, %{status: :ok, answer: slot.answer, grant: slot.grant}}

  defp join(%{trusted: peer, reveal: nil} = slot, "reveal", body)
       when is_binary(peer),
       do: {:write, %{slot | reveal: body}}

  defp join(_, _, _), do: :closed

  defp review(%{trusted: nil, camera: camera} = slot, peer, op, body)
       when peer != slot.new and
              ((camera and op == "scanned") or (not camera and op == "answer")),
       do: {:write, %{slot | trusted: peer, answer: body}}

  defp review(%{trusted: peer} = slot, peer, "read", _),
    do: {:read, %{status: :ok, reveal: slot.reveal}}

  defp review(
         %{trusted: peer, grant: nil, reveal: reveal} = slot,
         peer,
         "grant",
         body
       )
       when is_binary(reveal), do: {:write, %{slot | grant: body}}

  defp review(_, _, _, _), do: :closed
end
