defmodule Famichat.Chat.QrSignIn do
  @moduledoc """
  Private, single-node sign-in. Showing a code reserves a slot. Scanning
  binds one opposite role. Only the enrolled browser can grant, and only
  its paired browser can redeem the grant. A restart drops every slot.
  """
  use GenServer
  alias Famichat.Accounts
  alias Famichat.Auth.Identity
  alias Famichat.Auth.Sessions
  alias Famichat.Chat.DeviceLink
  alias Famichat.Chat.KeyPackages
  alias Famichat.Chat.Roster
  alias Famichat.Repo

  @ttl 120_000
  @limit 256

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @impl true
  def init(state) do
    Process.send_after(self(), :expire, 10_000)
    {:ok, state}
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def handle_info(:expire, slots) do
    Process.send_after(self(), :expire, 10_000)
    {:noreply, Map.reject(slots, fn {_, s} -> s.until <= now() end)}
  end

  @spec exchange(:signed_out | Accounts.UserDevice.t(), binary(), map()) ::
          map() | {:signed_in, Accounts.User.t(), map()}
  def exchange(device, csrf, body) do
    with true <- DeviceLink.enabled?(),
         {:ok, role, actor} <- bind_tab(device, csrf, body["cap"]),
         true <- body["role"] == Atom.to_string(role),
         {:ok, action} <- action(role, actor, body) do
      case GenServer.call(__MODULE__, {role, actor, action}) do
        {:redeem, slot} -> redeem(slot, body)
        reply -> reply
      end
    else
      _ -> %{status: :closed}
    end
  end

  defp bind_tab(device, csrf, cap)
       when is_binary(cap) and byte_size(cap) == 44,
       do: actor(device, :crypto.hash(:sha256, [csrf, cap]))

  defp bind_tab(_, _, _), do: :error

  defp actor(:signed_out, owner), do: {:ok, :new, owner}

  defp actor({:ok, d}, owner) do
    if Roster.enrolled?(d) do
      {:ok, :trusted,
       %{
         owner: owner,
         id: d.device_id,
         user: d.user_id,
         key: d.mls_signature_key,
         session: d.refresh_token_hash
       }}
    end
  end

  # Never retain arbitrary request maps, QR secrets, private keys or cookies.
  defp action(role, actor, %{"op" => op, "proof" => proof} = b)
       when op in ["show", "scan"] and is_binary(proof) and
              byte_size(proof) == 44 do
    with true <- op == "show" or valid_id?(b["id"]),
         {:ok, answer} <- answer(role, actor, b["key"]) do
      {:ok, {op, if(op == "scan", do: b["id"]), proof, answer}}
    end
  end

  defp action(role, _, %{"op" => op, "id" => id} = b) do
    value = b["value"]

    if valid_id?(id) do
      cond do
        op in ["cancel", "read"] or (role == :new and op == "finish") ->
          {:ok, {op, id, nil}}

        {role, op} in [{:new, "reveal"}, {:trusted, "grant"}] and
          is_binary(value) and byte_size(value) in 1..1024 ->
          {:ok, {op, id, value}}

        true ->
          :error
      end
    end
  end

  defp action(_, _, _), do: :error
  defp valid_id?(id), do: is_binary(id) and byte_size(id) == 32

  defp answer(:new, _, _), do: {:ok, nil}

  defp answer(:trusted, actor, key)
       when is_binary(key) and byte_size(key) == 88 do
    with {:ok, user} <- Identity.fetch_user(actor.user) do
      {:ok,
       %{
         name: user.username,
         peer: [
           %{
             device_id: actor.id,
             user_id: actor.user,
             signature_key: Base.encode64(actor.key)
           },
           key
         ]
       }}
    end
  end

  defp answer(_, _, _), do: :error

  @impl true
  def handle_call({role, actor, {"show", _, proof, answer}}, _, slots)
      when map_size(slots) < @limit do
    id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    slot = %{
      until: now() + @ttl,
      proof: proof,
      new: nil,
      trusted: nil,
      target: Ecto.UUID.generate(),
      answer: answer,
      reveal: nil,
      grant: nil
    }

    {:reply, %{status: :waiting, id: id},
     Map.put(slots, id, Map.put(slot, role, actor))}
  end

  def handle_call({role, actor, {"scan", id, proof, answer}}, _, slots) do
    case slots[id] do
      %{^role => nil, proof: ^proof} = s ->
        update(slots, id, %{s | role => actor, answer: answer || s.answer}, %{
          status: :paired
        })

      _ ->
        closed(slots)
    end
  end

  def handle_call({role, actor, {op, id, value}}, _, slots) do
    case slots[id] do
      %{^role => ^actor} = s ->
        if s.until > now(),
          do: step(slots, id, s, role, op, value),
          else: closed(Map.delete(slots, id))

      _ ->
        closed(slots)
    end
  end

  def handle_call(_, _, slots), do: closed(slots)
  defp closed(slots), do: {:reply, %{status: :closed}, slots}

  defp update(slots, id, s, reply) do
    if s.until > now(),
      do: {:reply, reply, Map.put(slots, id, s)},
      else: closed(Map.delete(slots, id))
  end

  defp step(slots, id, _, _, "cancel", _), do: closed(Map.delete(slots, id))

  defp step(slots, _, s, role, "read", _) do
    reply =
      cond do
        is_nil(s.new) or is_nil(s.trusted) ->
          %{status: :waiting}

        role == :trusted ->
          %{status: :paired, reveal: s.reveal, target: s.target}

        true ->
          %{
            status: :paired,
            target: s.target,
            answer: %{peer: s.answer.peer},
            username: s.grant && s.answer.name,
            grant: s.grant
          }
      end

    {:reply, reply, slots}
  end

  defp step(slots, id, %{trusted: t, reveal: nil} = s, :new, "reveal", value)
       when is_map(t),
       do: update(slots, id, %{s | reveal: value}, %{status: :waiting})

  defp step(slots, id, %{reveal: r, grant: nil} = s, :trusted, "grant", value)
       when is_binary(r),
       do: update(slots, id, %{s | grant: value}, %{status: :released})

  defp step(slots, id, %{grant: g} = s, :new, "finish", _) when is_binary(g),
    do: {:reply, {:redeem, s}, Map.delete(slots, id)}

  defp step(slots, _, _, _, _, _), do: closed(slots)

  # Consume once before doing any database or OpenMLS work. Recheck the exact
  # approving login under lock. KeyPackages verifies its Ed25519 signature
  # over the account, both devices and both keys, and validates the MLS bytes.
  defp redeem(
         %{trusted: %{id: by, user: uid}} = s,
         %{
           "approval" => %{"by" => by} = approval,
           "package" => encoded,
           "last" => fallback
         }
       ) do
    with {:ok, ordinary} <- package(encoded),
         {:ok, last} <- package(fallback),
         {:ok, user} <- Identity.fetch_user(uid),
         {:ok, issued} <-
           Repo.transact(fn -> enroll(s, user, ordinary, last, approval) end) do
      {:signed_in, user, issued}
    else
      _ -> %{status: :closed}
    end
  end

  defp redeem(_, _), do: %{status: :closed}

  defp enroll(
         %{trusted: t, target: id, until: deadline},
         user,
         ordinary,
         last,
         approval
       ) do
    sender = %{user_id: t.user, device_id: id}

    with true <- current_issuer?(t),
         {:ok, session} <-
           Sessions.start_session(user, %{id: id}, remember_device?: true),
         {:ok, _} <- KeyPackages.publish(sender, [ordinary], last, approval),
         true <- now() < deadline do
      {:ok, session}
    else
      _ -> {:error, :closed}
    end
  end

  defp current_issuer?(%{user: user, id: id, session: session, key: key}) do
    issuer =
      Enum.find(Accounts.lock_active_devices(user), &(&1.device_id == id))

    match?(%{refresh_token_hash: ^session, mls_signature_key: ^key}, issuer) and
      Sessions.lock_active_device?(user, id)
  end

  # Base64 of one 16 KiB KeyPackage.
  defp package(value) when is_binary(value) and byte_size(value) <= 21_848,
    do: Base.decode64(value)

  defp package(_), do: :error
end
