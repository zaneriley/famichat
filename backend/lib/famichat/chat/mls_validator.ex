defmodule Famichat.Chat.MlsValidator do
  @moduledoc """
  Checks MLS KeyPackages and commits with OpenMLS (step S3, ADR 013).

  The server cannot read messages, but it can check what is public: the
  signature of a KeyPackage, and that a commit is a valid next step of the
  group. It keeps the public state of each group (`PublicGroup` in OpenMLS)
  as bytes in `conversations.mls_public_group`. Each function is pure: the
  caller passes the state in and stores the state that comes back.

  The Rust code is `infra/mls_validator` (the checks and their tests) and
  `infra/mls_validator_nif` (this NIF). Devices are named by their MLS
  signature keys.

  Errors are `{:error, code, detail}`. `detail` is text for logs. The codes:

    * `:malformed` - the bytes are not the expected MLS structure;
    * `:wrong_kind` - another MLS message type;
    * `:wrong_ciphersuite` - not the one cipher suite (the hybrid
      post-quantum suite, `famichat_mls_validator::check::CIPHERSUITE`);
    * `:wrong_group` - another group id;
    * `:wrong_epoch` - the commit is not for the current epoch;
    * `:unsupported_proposal` - a proposal other than Add, Remove or Update;
    * `:signature_key_changed` - a member changed its signature key;
    * `:invalid` - a signature, a tree or another check of OpenMLS failed;
    * `:bad_state` - the stored state cannot be read (a server fault).

  The server cannot check the confirmation tag or the membership tag of a
  commit: they are keyed by secrets of the epoch, which only members have.
  """
  use Rustler,
    otp_app: :famichat,
    crate: :famichat_mls_validator_nif,
    path: "infra/mls_validator_nif",
    mode: if(Mix.env() == :prod, do: :release, else: :debug)

  @typedoc "The public state of one MLS group."
  @type state :: binary()

  @type code ::
          :malformed
          | :wrong_kind
          | :wrong_ciphersuite
          | :wrong_group
          | :wrong_epoch
          | :unsupported_proposal
          | :signature_key_changed
          | :invalid
          | :bad_state

  @type error :: {:error, code(), String.t()}

  @type key_package_info :: %{
          signature_key: binary(),
          credential: binary(),
          not_after: non_neg_integer()
        }

  @type group_summary :: %{
          group_id: binary(),
          epoch: non_neg_integer(),
          members: [binary()]
        }

  @type commit_summary :: %{
          epoch: non_neg_integer(),
          new_epoch: non_neg_integer(),
          sender: binary(),
          added: [binary()],
          removed: [binary()],
          members: [binary()]
        }

  @doc """
  Checks a KeyPackage (an MLSMessage): its structure, cipher suite, lifetime
  fields and signature. Returns its signature key, the identity of its basic
  credential and its `not_after` (seconds since the Unix epoch).
  """
  @spec check_key_package(binary()) :: {:ok, key_package_info()} | error()
  def check_key_package(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Starts the public state of a group from a GroupInfo (an MLSMessage) that
  carries the ratchet tree.
  """
  @spec start_group(binary()) :: {:ok, {state(), group_summary()}} | error()
  def start_group(_group_info), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Checks a commit (a PublicMessage) against the state and applies it.
  Returns the new state, and the devices that the commit adds and removes.
  """
  @spec apply_commit(state(), binary()) ::
          {:ok, {state(), commit_summary()}} | error()
  def apply_commit(_state, _commit), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Reads the group id, epoch and members of a state."
  @spec group_summary(state()) :: {:ok, group_summary()} | error()
  def group_summary(_state), do: :erlang.nif_error(:nif_not_loaded)
end
