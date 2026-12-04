defmodule Famichat.Chat.MlsHeaderTest do
  @moduledoc """
  The header reader against real MLS bytes.

  `test/support/fixtures/mls/golden_messages.json` is the output of OpenMLS:
  `backend/infra/famichat_mls_core/examples/golden_messages.rs` wrote it. Each entry
  carries the bytes and the values the reader must find in them.
  """
  use ExUnit.Case, async: true

  alias Famichat.Chat.MlsHeader

  @fixture_path Path.expand(
                  "../../support/fixtures/mls/golden_messages.json",
                  __DIR__
                )
  @external_resource @fixture_path
  @fixture @fixture_path |> File.read!() |> Jason.decode!()

  describe "golden bytes from OpenMLS" do
    test "the fixture holds commits and application messages at several epochs" do
      kinds = Enum.map(@fixture["messages"], &{&1["kind"], &1["epoch"]})

      assert {"commit", 0} in kinds
      assert {"application", 1} in kinds
      assert {"commit", 1} in kinds
      assert {"application", 2} in kinds
    end

    for entry <- @fixture["messages"] do
      @entry entry

      test "reads the header of: #{entry["name"]}" do
        bytes = Base.decode64!(@entry["bytes"])

        assert {:ok, header} = MlsHeader.read_framed(bytes)

        assert Atom.to_string(header.wire_format) == @entry["wire_format"]
        assert Atom.to_string(header.content_type) == @entry["content_type"]
        assert header.epoch == @entry["epoch"]

        assert Base.encode16(header.group_id, case: :lower) ==
                 @entry["group_id_hex"]

        assert header.authenticated_data_bytes ==
                 @entry["authenticated_data_bytes"]
      end
    end

    test "the group id is the 16 bytes of the conversation id" do
      conversation_id = @fixture["conversation_id"]

      for entry <- @fixture["messages"] do
        {:ok, header} =
          entry["bytes"] |> Base.decode64!() |> MlsHeader.read_framed()

        assert header.group_id == Ecto.UUID.dump!(conversation_id)
      end
    end

    test "a commit is a PublicMessage from a member" do
      for %{"kind" => "commit"} = entry <- @fixture["messages"] do
        {:ok, header} =
          entry["bytes"] |> Base.decode64!() |> MlsHeader.read_framed()

        assert header.wire_format == :public_message
        assert header.content_type == :commit
        assert header.sender_type == :member
      end
    end

    test "an application message is a PrivateMessage and hides its sender" do
      for %{"kind" => "application"} = entry <- @fixture["messages"] do
        {:ok, header} =
          entry["bytes"] |> Base.decode64!() |> MlsHeader.read_framed()

        assert header.wire_format == :private_message
        assert header.content_type == :application
        assert header.sender_type == nil
      end
    end

    test "an application message does not hold its plain text" do
      marker = @fixture["plain_text_marker"]

      for %{"kind" => "application"} = entry <- @fixture["messages"] do
        refute entry["bytes"] |> Base.decode64!() |> String.contains?(marker)
      end
    end

    test "the Welcome is an MLSMessage of wire format welcome" do
      bytes = Base.decode64!(@fixture["welcome"]["bytes"])

      assert MlsHeader.wire_format(bytes) == {:ok, :welcome}
      assert MlsHeader.read_framed(bytes) == {:error, :unexpected_wire_format}
    end

    test "reads the signature key, credential and lifetime of a KeyPackage" do
      expected = @fixture["key_package"]
      bytes = Base.decode64!(expected["bytes"])

      assert MlsHeader.wire_format(bytes) == {:ok, :key_package}
      assert {:ok, key_package} = MlsHeader.read_key_package(bytes)

      assert key_package.cipher_suite == @fixture["cipher_suite"]

      assert key_package.signature_key ==
               Base.decode64!(expected["signature_key"])

      assert key_package.not_after == expected["not_after"]
      assert key_package.not_before < key_package.not_after

      identity = expected["credential_identity"]

      assert key_package.credential ==
               <<expected["credential_type"]::16, byte_size(identity)>> <>
                 identity
    end

    test "the KeyPackages of one client carry one signature key and credential" do
      {:ok, single_use} =
        @fixture["key_package"]["bytes"]
        |> Base.decode64!()
        |> MlsHeader.read_key_package()

      {:ok, last_resort} =
        @fixture["last_resort_key_package"]["bytes"]
        |> Base.decode64!()
        |> MlsHeader.read_key_package()

      {:ok, other_client} =
        @fixture["sender_key_package"]["bytes"]
        |> Base.decode64!()
        |> MlsHeader.read_key_package()

      assert last_resort.signature_key == single_use.signature_key
      assert last_resort.credential == single_use.credential

      assert other_client.signature_key ==
               Base.decode64!(@fixture["sender_key_package"]["signature_key"])

      refute other_client.signature_key == single_use.signature_key
      refute other_client.credential == single_use.credential
    end

    test "a message that is cut short at any byte is not read as whole" do
      for entry <- @fixture["messages"] do
        bytes = Base.decode64!(entry["bytes"])
        {:ok, whole} = MlsHeader.read_framed(bytes)

        # The clear header ends before the content. A PrivateMessage is read
        # to its end, so every cut fails. A PublicMessage is read up to its
        # content type, so a cut inside the header fails.
        header_bytes = 4 + 1 + 16 + 8 + 1 + whole.authenticated_data_bytes

        for cut <- 0..(header_bytes - 1) do
          assert {:error, _reason} =
                   bytes |> binary_part(0, cut) |> MlsHeader.read_framed()
        end
      end

      key_package = Base.decode64!(@fixture["key_package"]["bytes"])

      for cut <- 0..(byte_size(key_package) - 1) do
        assert {:error, _reason} =
                 key_package
                 |> binary_part(0, cut)
                 |> MlsHeader.read_key_package()
      end
    end
  end

  describe "the layout of RFC 9420, section 6, on hand-built bytes" do
    @group_id <<0x0F, 0x1E, 0x2D, 0x3C, 0x4B, 0x5A, 0x49, 0x78, 0x86, 0x95,
                0xA4, 0xB3, 0xC2, 0xD1, 0xE0, 0xF9>>

    test "a PublicMessage: group id, epoch, sender, authenticated data, content type" do
      bytes =
        <<1::16, 1::16, 16, @group_id::binary, 7::64, 1, 3::32, 2, "ad", 3,
          "the commit follows">>

      assert MlsHeader.read_framed(bytes) ==
               {:ok,
                %{
                  wire_format: :public_message,
                  group_id: @group_id,
                  epoch: 7,
                  content_type: :commit,
                  sender_type: :member,
                  authenticated_data_bytes: 2
                }}
    end

    test "a PrivateMessage: group id, epoch, content type, then three vectors" do
      bytes =
        <<1::16, 2::16, 16, @group_id::binary, 0xFFFF_FFFF_FFFF::64, 1, 0, 3,
          "esd", 2, "ct">>

      assert MlsHeader.read_framed(bytes) ==
               {:ok,
                %{
                  wire_format: :private_message,
                  group_id: @group_id,
                  epoch: 0xFFFF_FFFF_FFFF,
                  content_type: :application,
                  sender_type: nil,
                  authenticated_data_bytes: 0
                }}

      assert MlsHeader.read_framed(bytes <> <<0>>) == {:error, :trailing_bytes}
    end

    test "a sender that is not a member has no leaf index" do
      for {type, name} <- [{3, :new_member_proposal}, {4, :new_member_commit}] do
        bytes = <<1::16, 1::16, 16, @group_id::binary, 0::64, type, 0, 3>>
        assert {:ok, %{sender_type: ^name}} = MlsHeader.read_framed(bytes)
      end

      external = <<1::16, 1::16, 16, @group_id::binary, 0::64, 2, 9::32, 0, 2>>

      assert {:ok, %{sender_type: :external, content_type: :proposal}} =
               MlsHeader.read_framed(external)
    end

    test "a vector length uses one, two or four bytes" do
      for size <- [0, 63, 64, 16_383, 16_384] do
        data = :binary.copy(<<0xA5>>, size)

        length =
          cond do
            size < 64 -> <<0::2, size::6>>
            size < 16_384 -> <<1::2, size::14>>
            true -> <<2::2, size::30>>
          end

        bytes =
          <<1::16, 1::16, 16, @group_id::binary, 1::64, 1, 0::32,
            length::binary, data::binary, 3>>

        assert {:ok, %{authenticated_data_bytes: ^size}} =
                 MlsHeader.read_framed(bytes)
      end
    end

    test "a vector length that is longer than it must be is malformed" do
      # 5 in two bytes, 5 in four bytes, 100 in four bytes, and the prefix 11.
      for length <- [
            <<1::2, 5::14>>,
            <<2::2, 5::30>>,
            <<2::2, 100::30>>,
            <<3::2, 5::6>>
          ] do
        bytes =
          <<1::16, 2::16, length::binary, :binary.copy(<<0>>, 200)::binary>>

        assert MlsHeader.read_framed(bytes) == {:error, :malformed_length}
      end
    end

    test "only MLS 1.0 and the known wire formats, content types and senders" do
      assert MlsHeader.read_framed(<<>>) == {:error, :truncated}

      assert MlsHeader.read_framed(<<2::16, 1::16>>) ==
               {:error, :unsupported_version}

      assert MlsHeader.read_framed(<<1::16, 9::16>>) ==
               {:error, :unknown_wire_format}

      assert MlsHeader.read_framed(
               <<1::16, 2::16, 16, @group_id::binary, 0::64, 0>>
             ) ==
               {:error, :unknown_content_type}

      assert MlsHeader.read_framed(
               <<1::16, 1::16, 16, @group_id::binary, 0::64, 0>>
             ) ==
               {:error, :unknown_sender_type}

      assert MlsHeader.read_key_package(<<1::16, 3::16>>) ==
               {:error, :unexpected_wire_format}
    end
  end
end
