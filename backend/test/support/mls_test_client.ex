defmodule Famichat.MlsTestClient do
  @moduledoc """
  A real OpenMLS client for tests and the measurement harness.

  The server checks every KeyPackage and commit with OpenMLS
  (`Famichat.Chat.MlsValidator`), so tests send real MLS bytes. One client is
  one device. A commit stays pending until `merge!/2` (the server accepted
  it) or `discard!/2` (the server refused it).

  The Rust code is `infra/mls_test_client`. It is compiled in the test build
  only.
  """
  use Rustler,
    otp_app: :famichat,
    crate: :famichat_mls_test_client,
    path: "infra/mls_test_client",
    mode: :debug

  @type t :: reference()

  @doc false
  def new(_identity), do: nif()
  @doc false
  def signature_key(_client), do: nif()
  @doc false
  def key_package(_client), do: nif()
  @doc false
  def create_group(_client, _group_id), do: nif()
  @doc false
  def group_info(_client, _group_id), do: nif()
  @doc false
  def epoch(_client, _group_id), do: nif()
  @doc false
  def add(_client, _group_id, _key_packages), do: nif()
  @doc false
  def remove(_client, _group_id, _signature_keys), do: nif()
  @doc false
  def update(_client, _group_id), do: nif()
  @doc false
  def merge(_client, _group_id), do: nif()
  @doc false
  def discard(_client, _group_id), do: nif()
  @doc false
  def forget(_client, _group_id), do: nif()
  @doc false
  def join(_client, _welcome), do: nif()
  @doc false
  def send(_client, _group_id, _plaintext), do: nif()
  @doc false
  def process(_client, _group_id, _message), do: nif()

  # The real client core, through its JSON host interface (`Famichat.CoreHost`).
  @doc false
  def core_new(_device_id, _user_id), do: nif()
  @doc false
  def core_key_package(_core, _now, _last_resort), do: nif()
  @doc false
  def core_step(_core, _conversation_id, _now, _event_json), do: nif()
  @doc false
  def core_save(_core), do: nif()
  @doc false
  def core_load(_saved), do: nif()

  defp nif, do: :erlang.nif_error(:nif_not_loaded)

  # -- The same functions, raising on error ----------------------------------

  @doc "A new client (device) with a basic credential of `identity`."
  @spec new!(binary()) :: t()
  def new!(identity), do: ok!(new(identity))

  @doc "The public signature key of the client."
  @spec signature_key!(t()) :: binary()
  def signature_key!(client), do: ok!(signature_key(client))

  @doc "A new KeyPackage (an MLSMessage)."
  @spec key_package!(t()) :: binary()
  def key_package!(client), do: ok!(key_package(client))

  @doc """
  Creates the group of a conversation (group id = the 16 bytes of its id).
  Returns the GroupInfo at epoch 0, which goes with the first commit.
  """
  @spec create_group!(t(), Ecto.UUID.t()) :: binary()
  def create_group!(client, conversation_id),
    do: ok!(create_group(client, gid(conversation_id)))

  @doc "The GroupInfo at the current epoch."
  @spec group_info!(t(), Ecto.UUID.t()) :: binary()
  def group_info!(client, conversation_id),
    do: ok!(group_info(client, gid(conversation_id)))

  @doc "The current epoch of the client's group."
  @spec epoch!(t(), Ecto.UUID.t()) :: non_neg_integer()
  def epoch!(client, conversation_id),
    do: ok!(epoch(client, gid(conversation_id)))

  @doc "A pending commit that adds the KeyPackages. Returns `{commit, welcome}`."
  @spec add!(t(), Ecto.UUID.t(), [binary()]) :: {binary(), binary()}
  def add!(client, conversation_id, key_packages),
    do: ok!(add(client, gid(conversation_id), key_packages))

  @doc "A pending commit that removes the members with these signature keys."
  @spec remove!(t(), Ecto.UUID.t(), [binary()]) :: binary()
  def remove!(client, conversation_id, signature_keys),
    do: ok!(remove(client, gid(conversation_id), signature_keys))

  @doc "A pending commit that renews the client's own leaf."
  @spec update!(t(), Ecto.UUID.t()) :: binary()
  def update!(client, conversation_id),
    do: ok!(update(client, gid(conversation_id)))

  @doc "Merges the pending commit. Returns the new epoch."
  @spec merge!(t(), Ecto.UUID.t()) :: non_neg_integer()
  def merge!(client, conversation_id),
    do: ok!(merge(client, gid(conversation_id)))

  @doc "Drops the pending commit. Returns the epoch."
  @spec discard!(t(), Ecto.UUID.t()) :: non_neg_integer()
  def discard!(client, conversation_id),
    do: ok!(discard(client, gid(conversation_id)))

  @doc "Deletes the client's group (a removed device, before it joins again)."
  @spec forget!(t(), Ecto.UUID.t()) :: :ok
  def forget!(client, conversation_id) do
    ok!(forget(client, gid(conversation_id)))
    :ok
  end

  @doc "Joins a group from a Welcome. Returns the conversation id."
  @spec join!(t(), binary()) :: Ecto.UUID.t()
  def join!(client, welcome),
    do: client |> join(welcome) |> ok!() |> Ecto.UUID.load!()

  @doc "An application message."
  @spec send!(t(), Ecto.UUID.t(), binary()) :: binary()
  def send!(client, conversation_id, plaintext),
    do: ok!(send(client, gid(conversation_id), plaintext))

  @doc """
  Processes a message of another member: `{:commit, new_epoch}` or
  `{:application, plaintext}`.
  """
  @spec process!(t(), Ecto.UUID.t(), binary()) ::
          {:commit, non_neg_integer()} | {:application, binary()}
  def process!(client, conversation_id, message),
    do: ok!(process(client, gid(conversation_id), message))

  defp gid(conversation_id), do: Ecto.UUID.dump!(conversation_id)

  defp ok!({:ok, value}), do: value
  defp ok!({:error, reason}), do: raise("MLS test client: #{reason}")
end
