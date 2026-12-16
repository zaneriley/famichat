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

  def enabled?, do: Application.get_env(:famichat, :number_link, false)

  def subscribe(user),
    do: Phoenix.PubSub.subscribe(Famichat.PubSub, topic(user))

  defp topic(user), do: "device-link:" <> user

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
              op in ~w(start answer reveal grant read cancel decline complete) do
    String.match?(id, ~r/\A[0-9a-f]{32}\z/)
  end

  defp valid?(%{"op" => "peek"} = msg), do: map_size(msg) == 1
  defp valid?(_), do: false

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

    slot =
      case state[user] do
        %{until: deadline} = slot when deadline > now -> slot
        _ -> %{until: now + @ttl, seen: []}
      end

    case step(slot, actor, msg) do
      {:write, next} when map_size(state) < @limit or is_map_key(state, user) ->
        notify(user)

        next =
          if msg["op"] == "start", do: %{next | until: now + @ttl}, else: next

        {:reply, %{status: :ok}, Map.put(state, user, next)}

      {:read, reply} ->
        {:reply, reply, state}

      _ ->
        {:reply, %{status: :closed}, state}
    end
  end

  # A cancellation leaves a tombstone. A delayed start cannot resurrect it.
  defp step(%{new: _} = slot, actor, %{"op" => op, "id" => id} = msg) do
    cond do
      slot.id != id ->
        :closed

      op == "complete" and actor == {:trusted, slot.new} and
          not is_nil(slot.grant) ->
        {:write, Map.take(slot, [:seen, :until])}

      op == "decline" and elem(actor, 0) == :trusted and is_nil(slot.trusted) ->
        {:write, Map.take(slot, [:seen, :until])}

      op == "cancel" and owns_link?(slot, actor) ->
        {:write, Map.take(slot, [:seen, :until])}

      actor == {:new, slot.new} ->
        join(slot, op, msg["body"])

      elem(actor, 0) == :trusted ->
        review(slot, elem(actor, 1), op, msg["body"])

      true ->
        :closed
    end
  end

  defp step(%{trusted: nil} = slot, {:trusted, _}, %{"op" => "peek"}) do
    {:read, %{status: :pending, id: slot.id, commitment: slot.commitment}}
  end

  defp step(slot, {:new, device}, %{
         "op" => "start",
         "id" => id,
         "body" => commitment
       })
       when length(slot.seen) < 6 and byte_size(commitment) == 44 do
    if id in slot.seen do
      :closed
    else
      {:write,
       %{
         id: id,
         new: device,
         commitment: commitment,
         trusted: nil,
         answer: nil,
         reveal: nil,
         grant: nil,
         seen: [id | slot.seen],
         until: slot.until
       }}
    end
  end

  defp step(_, _, _), do: :closed

  defp owns_link?(slot, {:new, id}), do: slot.new == id
  defp owns_link?(slot, {:trusted, id}), do: slot.trusted == id

  defp join(slot, "read", _),
    do: {:read, %{status: :ok, answer: slot.answer, grant: slot.grant}}

  defp join(%{trusted: peer, reveal: nil} = slot, "reveal", body)
       when not is_nil(peer),
       do: {:write, %{slot | reveal: body}}

  defp join(_, _, _), do: :closed

  defp review(%{trusted: nil} = slot, peer, "answer", body)
       when peer != slot.new,
       do: {:write, %{slot | trusted: peer, answer: body}}

  defp review(%{trusted: peer} = slot, peer, "read", _),
    do: {:read, %{status: :ok, reveal: slot.reveal}}

  defp review(
         %{trusted: peer, grant: nil, reveal: reveal} = slot,
         peer,
         "grant",
         body
       )
       when not is_nil(reveal), do: {:write, %{slot | grant: body}}

  defp review(_, _, _, _), do: :closed
end
