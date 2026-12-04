defmodule Famichat.VaultTest do
  # Not async: two tests swap the vault key in the application env.
  use Famichat.DataCase, async: false

  import Bitwise

  alias Famichat.Accounts.Types.EncryptedBinary
  alias Famichat.Accounts.User
  alias Famichat.Vault

  # Written by cloak 1.1.4 (Cloak.Ciphers.AES.GCM, tag "AES.GCM.V1") under the
  # dev/test key in config/runtime.exs, before cloak was removed. They prove
  # that values stored by the old vault still decrypt.
  @cloak_written [
    {"", "AQpBRVMuR0NNLlYxXHvUkbx3WVkCPf+Hq7BavSJm8PId3G2eNreCLonvVQg="},
    {"a", "AQpBRVMuR0NNLlYxDoijNyFx2dPw00gb1Sy2h1MhZERrwGT4SZBHN91M1z29"},
    {"parent@example.com",
     "AQpBRVMuR0NNLlYxfDrksvkxubbY+ADt6g3IRitFuALgRqbLdlhpovjnSGYd7mWCUioj6yMLFnzzF4JV8Qg="},
    {"ユーザー@例え.jp",
     "AQpBRVMuR0NNLlYxCLqDSyc6qp3P4+kQI3F7G9B2T8ELB8UDCa/6+7RKYAqpm3Kv6cyrYlBaS6ULJPa58YVgWWnN"},
    {String.duplicate("x", 1000),
     "AQpBRVMuR0NNLlYxNY5VAVAnrqlCwrt9ViPoQCpWQIvwzEMMt+M8sfp5MXyRrQHGDA+hfHvoMdHRIaPIi+O9F+/pZi6Gct1C7pKFp+61K1u0Qdigy/LpdciivsDpro8XrxHyyBJUNiBosjkXzudBcxBL+XVSL50YTGkzBnewZ1aaTTYOh6WTWTAv8b2tjNZvuNEVaH08YHrhqqhwpo+MpTkhA1LGkBTuBpnkzPj8nRLHXfLvxbpnvuEuyMxyGWYz/N6eVmM+EokWt9iemXumiXT47T/EIdP9ufL9cToXpnZ9evJIXZIG+VMWc04YJnVMhuNs7/rX9qDbkKM6GssfyU9IfunBp3uHozQxbe9+Uyxuc6PBGmGKfcGCcj4QNHVVEU5EiemNdtOjQ9muz2cX+uIFTIrW1vhJCkwByi1zhqbRbgJ8tH/c+X0oecROeKLHFE8idp0NWZetF2TiKdBiTm8qlCblpxHqZD2aKWVFWL1GHEhDRLUjrx6omWiOpozBj72t7z8nA2xCFWGp/rmaa1AmHNskLCw/nx6XwydghLkH4ATIyplTG7NY84lqfwqaXG4ABoi47+3IW5RP0bnhaGbK2mGU0595RlfI4neenYttAyZJFLmMKkwYiB3r21cIOawBKUB5EfbgqiBmRqLMf3niQFxuWFFb3EcGJI28atAVwiKpIefGd0+ScZ2SWPJ2yRD5Q1LJlhx5uy1qchMrk/simcao++YeOtKltevDJCcxCNu0A1MdizoQcBwTSozE7zuGnNFam1tE9Z1xqQ3p9iYtMBtHqks6MdFC7gfMimbgNSDuZOKOAkjQ1KW2Kwm+1BmWbFAMGI6bCVGqGXttITOrKC+SR3GZuZJLtMbf68d0AKSGuXo/LWysJgM30hyU9GQG7zfogUA+CW7xA4z5m4Tqnr+nDpVpiYex9QgEfg8uEVL5oe6AAQhRGkWpEu2jYQwIYXkV7prQj4GQ08+B2fYplJYzf8B66TUHb7CgWH9umdA3vCT70TzNLPrIkgc9+SDjQ/GwPVKCQuMYa4OlATbRNkrGyjXfumjV/Yu517tNX9coodsGyDxim69nQEub0pw5/8HJkGoIGuLyG2av0ZnA9rhhzgKJnSD9xqCcVCREklSd9IOGnvI21k9pJHq8qnB8dcSOTj8pEyZR1uL28TQWSLeoBWiVRGYk0bBwswIIYKguczyH7xOdFvkh3Q7OVpBQRTTNHigqkdKvQjV4S24fTrv1OfRnulRhlknHjuBwH3JGJ8R5LOWsRzbXTEMH6g0yCU2OYqMN5VtCFrWVaSBN0C29t3sMFeklx5wd8Mr2UF8wTfIX9v1zHWhi2RcrdKnmalpXH66ncBstxX196ksAC12fQUB2gFjFUPvo15XeBgAn"}
  ]

  describe "values written by cloak 1.1.4" do
    test "decrypt to the original plaintext" do
      for {plaintext, b64} <- @cloak_written do
        assert Vault.decrypt(Base.decode64!(b64)) == {:ok, plaintext}
      end
    end

    test "load through the Ecto type" do
      for {plaintext, b64} <- @cloak_written do
        assert EncryptedBinary.load(Base.decode64!(b64)) == {:ok, plaintext}
      end
    end
  end

  describe "encrypt/1" do
    test "round-trips, and uses the cloak byte layout" do
      plaintexts = [
        "",
        "a",
        "parent@example.com",
        "ユーザー@例え.jp",
        :crypto.strong_rand_bytes(4096)
      ]

      for plaintext <- plaintexts do
        ciphertext = Vault.encrypt!(plaintext)

        assert <<1, 10, "AES.GCM.V1", _iv::binary-16, _tag::binary-16,
                 body::binary>> =
                 ciphertext

        assert byte_size(body) == byte_size(plaintext)
        assert Vault.decrypt!(ciphertext) == plaintext
      end
    end

    test "uses a fresh IV each time" do
      ciphertexts = for _ <- 1..200, do: Vault.encrypt!("same plaintext")
      assert ciphertexts |> Enum.uniq() |> length() == 200
    end
  end

  describe "decrypt/1 fails closed" do
    test "a flip of any single bit is rejected" do
      ciphertext = Vault.encrypt!("role=user ")

      for byte <- 0..(byte_size(ciphertext) - 1), bit <- 0..7 do
        <<head::binary-size(^byte), b, rest::binary>> = ciphertext
        tampered = head <> <<bxor(b, 1 <<< bit)>> <> rest
        assert Vault.decrypt(tampered) == {:error, :invalid_ciphertext}
        assert_raise Vault.DecryptError, fn -> Vault.decrypt!(tampered) end
      end
    end

    test "the cloak AES-CTR bit-flip forgery (EEF-CVE-2026-95105) does not work" do
      # The advisory's attack: XOR known plaintext into the body to swap it
      # for a chosen value of the same length. The GCM tag catches the change.
      ciphertext = Vault.encrypt!("role=user ")
      header_bytes = byte_size(ciphertext) - 10
      <<header::binary-size(^header_bytes), body::binary>> = ciphertext

      forged =
        header <> :crypto.exor(body, :crypto.exor("role=user ", "role=admin"))

      assert Vault.decrypt(forged) == {:error, :invalid_ciphertext}
    end

    test "truncated values, wrong tags, and empty input are rejected" do
      ciphertext = Vault.encrypt!("parent@example.com")

      for n <- 0..(byte_size(ciphertext) - 1) do
        assert Vault.decrypt(binary_part(ciphertext, 0, n)) ==
                 {:error, :invalid_ciphertext}
      end

      <<_header::binary-12, rest::binary>> = ciphertext

      assert Vault.decrypt(<<1, 10, "AES.CTR.V1">> <> rest) ==
               {:error, :invalid_ciphertext}

      assert Vault.decrypt(<<1, 10, "AES.GCM.V2">> <> rest) ==
               {:error, :invalid_ciphertext}
    end

    test "a value encrypted under another key is rejected" do
      ciphertext = Vault.encrypt!("parent@example.com")
      original = Application.fetch_env!(:famichat, Vault)

      try do
        Application.put_env(:famichat, Vault,
          key: :crypto.strong_rand_bytes(32)
        )

        assert Vault.decrypt(ciphertext) == {:error, :invalid_ciphertext}
      after
        Application.put_env(:famichat, Vault, original)
      end
    end

    test "a wrong-size key is refused" do
      original = Application.fetch_env!(:famichat, Vault)

      try do
        Application.put_env(:famichat, Vault,
          key: :crypto.strong_rand_bytes(16)
        )

        assert_raise ArgumentError, fn -> Vault.encrypt!("x") end
      after
        Application.put_env(:famichat, Vault, original)
      end
    end
  end

  describe "EncryptedBinary in the database" do
    test "stores ciphertext, not the email" do
      user =
        Famichat.ChatFixtures.user_fixture(%{email: "vault-check@example.com"})

      %{rows: [[stored]]} =
        Repo.query!("SELECT email FROM users WHERE id = $1", [
          Ecto.UUID.dump!(user.id)
        ])

      refute stored =~ "vault-check"
      assert Vault.decrypt!(stored) == "vault-check@example.com"
      assert Repo.get!(User, user.id).email == "vault-check@example.com"
    end

    test "a changed database value does not load" do
      user =
        Famichat.ChatFixtures.user_fixture(%{email: "vault-check@example.com"})

      Repo.query!(
        "UPDATE users SET email = set_byte(email, length(email) - 1, " <>
          "get_byte(email, length(email) - 1) # 1) WHERE id = $1",
        [Ecto.UUID.dump!(user.id)]
      )

      assert_raise ArgumentError, fn -> Repo.get!(User, user.id) end
    end
  end
end
