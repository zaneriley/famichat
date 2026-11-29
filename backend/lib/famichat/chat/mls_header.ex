defmodule Famichat.Chat.MlsHeader do
  @moduledoc """
  Reads the clear header of an MLS message (RFC 9420).

  The server is an MLS delivery service (ADR 013). It cannot decrypt a message
  and, for now, it does not check a signature. It only reads the fields that
  MLS sends in the clear, so that the conversation log can order commits and
  messages by the epoch that is really in the bytes and not by one the sender
  states beside them.

  Layout read here (RFC 9420, section 6):

      struct {
          ProtocolVersion version = mls10;      // uint16, mls10 = 1
          WireFormat wire_format;               // uint16
          select (MLSMessage.wire_format) {
              case mls_public_message:  PublicMessage;    // 1
              case mls_private_message: PrivateMessage;   // 2
              case mls_welcome:         Welcome;          // 3
              case mls_group_info:      GroupInfo;        // 4
              case mls_key_package:     KeyPackage;       // 5
          };
      } MLSMessage;

      struct {                                  // start of a PublicMessage
          opaque group_id<V>;
          uint64 epoch;
          Sender sender;                        // uint8 type, then uint32 for
                                                // member(1) and external(2)
          opaque authenticated_data<V>;
          ContentType content_type;             // uint8: application(1),
                                                // proposal(2), commit(3)
          ...
      } FramedContent;

      struct {
          opaque group_id<V>;
          uint64 epoch;
          ContentType content_type;
          opaque authenticated_data<V>;
          opaque encrypted_sender_data<V>;
          opaque ciphertext<V>;
      } PrivateMessage;

  `<V>` is a vector whose length is a variable-length integer (section 2.1.2):
  the two high bits of the first byte give the size of the length (00: one
  byte, 01: two bytes, 10: four bytes, 11: invalid), and a length must use the
  smallest size that holds it.

  For a KeyPackage (section 10) the reader also walks to the leaf node, to read
  the signature key, the credential and the lifetime of the client.

  Nothing here is a cryptographic check.
  """

  @mls10 1

  @wire_formats %{
    1 => :public_message,
    2 => :private_message,
    3 => :welcome,
    4 => :group_info,
    5 => :key_package
  }

  @content_types %{1 => :application, 2 => :proposal, 3 => :commit}

  @sender_types %{
    1 => :member,
    2 => :external,
    3 => :new_member_proposal,
    4 => :new_member_commit
  }

  # LeafNodeSource key_package(1): the only source a KeyPackage may carry.
  @leaf_node_source_key_package 1

  @credential_basic 1
  @credential_x509 2

  @type wire_format ::
          :public_message
          | :private_message
          | :welcome
          | :group_info
          | :key_package
  @type content_type :: :application | :proposal | :commit
  @type sender_type ::
          :member | :external | :new_member_proposal | :new_member_commit

  @type framed :: %{
          wire_format: :public_message | :private_message,
          group_id: binary(),
          epoch: non_neg_integer(),
          content_type: content_type(),
          sender_type: sender_type() | nil,
          authenticated_data_bytes: non_neg_integer()
        }

  @type key_package :: %{
          cipher_suite: non_neg_integer(),
          signature_key: binary(),
          credential: binary(),
          not_before: non_neg_integer(),
          not_after: non_neg_integer()
        }

  @type reason ::
          :truncated
          | :malformed_length
          | :unsupported_version
          | :unknown_wire_format
          | :unexpected_wire_format
          | :unknown_content_type
          | :unknown_sender_type
          | :unsupported_credential
          | :not_a_key_package_leaf
          | :trailing_bytes

  @doc """
  Reads the wire format of an MLSMessage.
  """
  @spec wire_format(binary()) :: {:ok, wire_format()} | {:error, reason()}
  def wire_format(bytes) when is_binary(bytes) do
    with {:ok, wire_format, _rest} <- message_start(bytes) do
      {:ok, wire_format}
    end
  end

  @doc """
  Reads the header of a PublicMessage or a PrivateMessage.

  The sender of a PrivateMessage is encrypted, so `sender_type` is `nil` for
  it. A PrivateMessage is read to its end and must have no bytes after it. A
  PublicMessage is read up to its content type; the content, the signature and
  the membership tag after it are not read.
  """
  @spec read_framed(binary()) :: {:ok, framed()} | {:error, reason()}
  def read_framed(bytes) when is_binary(bytes) do
    case message_start(bytes) do
      {:ok, :public_message, rest} -> read_public_message(rest)
      {:ok, :private_message, rest} -> read_private_message(rest)
      {:ok, _other, _rest} -> {:error, :unexpected_wire_format}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Reads what the server keeps about the client from a KeyPackage: its
  signature key, its credential (the serialized `Credential` struct) and its
  lifetime (seconds since the Unix epoch).

  The KeyPackage is read to its end and must have no bytes after it.
  """
  @spec read_key_package(binary()) :: {:ok, key_package()} | {:error, reason()}
  def read_key_package(bytes) when is_binary(bytes) do
    case message_start(bytes) do
      {:ok, :key_package, rest} -> read_key_package_body(rest)
      {:ok, _other, _rest} -> {:error, :unexpected_wire_format}
      {:error, reason} -> {:error, reason}
    end
  end

  # -- MLSMessage -------------------------------------------------------------

  defp message_start(<<@mls10::16, wire_format::16, rest::binary>>) do
    case Map.fetch(@wire_formats, wire_format) do
      {:ok, name} -> {:ok, name, rest}
      :error -> {:error, :unknown_wire_format}
    end
  end

  defp message_start(<<_version::16, _wire_format::16, _rest::binary>>),
    do: {:error, :unsupported_version}

  defp message_start(_bytes), do: {:error, :truncated}

  # -- PublicMessage ----------------------------------------------------------

  defp read_public_message(bytes) do
    with {:ok, group_id, rest} <- vector(bytes),
         {:ok, epoch, rest} <- uint64(rest),
         {:ok, sender_type, rest} <- sender(rest),
         {:ok, authenticated_data, rest} <- vector(rest),
         {:ok, content_type, _rest} <- content_type(rest) do
      {:ok,
       %{
         wire_format: :public_message,
         group_id: group_id,
         epoch: epoch,
         content_type: content_type,
         sender_type: sender_type,
         authenticated_data_bytes: byte_size(authenticated_data)
       }}
    end
  end

  defp sender(<<type, rest::binary>>) do
    case Map.fetch(@sender_types, type) do
      {:ok, name} when name in [:member, :external] ->
        case rest do
          <<_index::32, rest::binary>> -> {:ok, name, rest}
          _ -> {:error, :truncated}
        end

      {:ok, name} ->
        {:ok, name, rest}

      :error ->
        {:error, :unknown_sender_type}
    end
  end

  defp sender(_bytes), do: {:error, :truncated}

  # -- PrivateMessage ---------------------------------------------------------

  defp read_private_message(bytes) do
    with {:ok, group_id, rest} <- vector(bytes),
         {:ok, epoch, rest} <- uint64(rest),
         {:ok, content_type, rest} <- content_type(rest),
         {:ok, authenticated_data, rest} <- vector(rest),
         {:ok, _encrypted_sender_data, rest} <- vector(rest),
         {:ok, _ciphertext, rest} <- vector(rest),
         :ok <- finished(rest) do
      {:ok,
       %{
         wire_format: :private_message,
         group_id: group_id,
         epoch: epoch,
         content_type: content_type,
         sender_type: nil,
         authenticated_data_bytes: byte_size(authenticated_data)
       }}
    end
  end

  # -- KeyPackage -------------------------------------------------------------
  #
  #     struct {
  #         ProtocolVersion version;
  #         CipherSuite cipher_suite;           // uint16
  #         HPKEPublicKey init_key;             // opaque <V>
  #         LeafNode leaf_node;
  #         Extension extensions<V>;
  #         opaque signature<V>;
  #     } KeyPackage;
  #
  #     struct {
  #         HPKEPublicKey encryption_key;       // opaque <V>
  #         SignaturePublicKey signature_key;   // opaque <V>
  #         Credential credential;
  #         Capabilities capabilities;          // five vectors
  #         LeafNodeSource leaf_node_source;    // uint8, key_package = 1
  #         Lifetime lifetime;                  // uint64 not_before, not_after
  #         Extension extensions<V>;
  #         opaque signature<V>;
  #     } LeafNode;

  defp read_key_package_body(<<@mls10::16, cipher_suite::16, rest::binary>>) do
    with {:ok, _init_key, rest} <- vector(rest),
         {:ok, _encryption_key, rest} <- vector(rest),
         {:ok, signature_key, rest} <- vector(rest),
         {:ok, credential, rest} <- credential(rest),
         {:ok, rest} <- skip_vectors(rest, 5),
         {:ok, not_before, not_after, rest} <- lifetime(rest),
         # leaf node extensions and signature, KeyPackage extensions and
         # signature
         {:ok, rest} <- skip_vectors(rest, 4),
         :ok <- finished(rest) do
      {:ok,
       %{
         cipher_suite: cipher_suite,
         signature_key: signature_key,
         credential: credential,
         not_before: not_before,
         not_after: not_after
       }}
    end
  end

  defp read_key_package_body(<<_version::16, _suite::16, _rest::binary>>),
    do: {:error, :unsupported_version}

  defp read_key_package_body(_bytes), do: {:error, :truncated}

  # Returns the serialized Credential: its type and its one vector (the
  # identity of a basic credential, the certificate chain of an X.509 one).
  defp credential(<<type::16, rest::binary>> = bytes)
       when type in [@credential_basic, @credential_x509] do
    with {:ok, _body, after_credential} <- vector(rest) do
      size = byte_size(bytes) - byte_size(after_credential)
      <<credential::binary-size(^size), _::binary>> = bytes
      {:ok, credential, after_credential}
    end
  end

  defp credential(<<_type::16, _rest::binary>>),
    do: {:error, :unsupported_credential}

  defp credential(_bytes), do: {:error, :truncated}

  defp lifetime(
         <<@leaf_node_source_key_package, not_before::64, not_after::64,
           rest::binary>>
       ),
       do: {:ok, not_before, not_after, rest}

  defp lifetime(<<source, _rest::binary>>)
       when source != @leaf_node_source_key_package,
       do: {:error, :not_a_key_package_leaf}

  defp lifetime(_bytes), do: {:error, :truncated}

  # -- Primitives -------------------------------------------------------------

  defp uint64(<<value::64, rest::binary>>), do: {:ok, value, rest}
  defp uint64(_bytes), do: {:error, :truncated}

  defp content_type(<<type, rest::binary>>) do
    case Map.fetch(@content_types, type) do
      {:ok, name} -> {:ok, name, rest}
      :error -> {:error, :unknown_content_type}
    end
  end

  defp content_type(_bytes), do: {:error, :truncated}

  defp vector(bytes) do
    with {:ok, length, rest} <- vector_length(bytes) do
      case rest do
        <<value::binary-size(^length), rest::binary>> -> {:ok, value, rest}
        _ -> {:error, :truncated}
      end
    end
  end

  # RFC 9420, section 2.1.2. A length that does not use the smallest encoding
  # is malformed, as is the prefix 11.
  defp vector_length(<<0::2, length::6, rest::binary>>),
    do: {:ok, length, rest}

  defp vector_length(<<1::2, length::14, rest::binary>>) when length >= 64,
    do: {:ok, length, rest}

  defp vector_length(<<2::2, length::30, rest::binary>>)
       when length >= 16_384,
       do: {:ok, length, rest}

  defp vector_length(<<1::2, _length::14, _rest::binary>>),
    do: {:error, :malformed_length}

  defp vector_length(<<2::2, _length::30, _rest::binary>>),
    do: {:error, :malformed_length}

  defp vector_length(<<3::2, _::6, _rest::binary>>),
    do: {:error, :malformed_length}

  defp vector_length(_bytes), do: {:error, :truncated}

  defp skip_vectors(bytes, 0), do: {:ok, bytes}

  defp skip_vectors(bytes, count) do
    with {:ok, _value, rest} <- vector(bytes) do
      skip_vectors(rest, count - 1)
    end
  end

  defp finished(<<>>), do: :ok
  defp finished(_bytes), do: {:error, :trailing_bytes}
end
