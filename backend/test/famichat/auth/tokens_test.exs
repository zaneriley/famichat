defmodule Famichat.Auth.TokensTest do
  use Famichat.DataCase, async: true

  alias Famichat.Accounts.User
  alias Famichat.Auth.Tokens
  alias Famichat.Auth.Tokens.IssuedToken
  alias Famichat.Repo

  describe "issue/3 for ledgered kinds" do
    test "applies default ttl and populates ledger metadata" do
      payload = %{"household_id" => Ecto.UUID.generate(), "role" => "member"}

      assert {:ok, %IssuedToken{} = issued} = Tokens.issue(:invite, payload)
      assert issued.class == :ledgered
      assert issued.record.context == "invite"
      assert issued.record.kind == "invite"
      assert issued.record.audience == "registrant"
      assert is_binary(issued.raw)
      assert issued.record.subject_id == nil

      diff = DateTime.diff(issued.expires_at, issued.issued_at)
      assert_in_delta diff, Tokens.default_ttl(:invite), 2
    end

    test "allows overriding ttl" do
      payload = %{"household_id" => Ecto.UUID.generate(), "role" => "member"}

      assert {:ok, %IssuedToken{} = issued} =
               Tokens.issue(:invite, payload, ttl: 120)

      diff = DateTime.diff(issued.expires_at, issued.issued_at)
      assert_in_delta diff, 120, 2
    end
  end

  describe "issue/3 for invite_registration (ledgered)" do
    test "returns ledgered token with registrant audience" do
      payload = %{"invite_token_id" => Ecto.UUID.generate()}

      assert {:ok, %IssuedToken{} = issued} =
               Tokens.issue(:invite_registration, payload)

      assert issued.class == :ledgered
      assert issued.audience == :registrant

      assert {:ok, fetched} = Tokens.fetch(:invite_registration, issued.raw)
      assert fetched.payload["invite_token_id"] == payload["invite_token_id"]
    end
  end

  describe "fetch/3" do
    test "delegates to the underlying token helpers" do
      user = insert_user(%{username: "alice"})
      payload = %{"user_id" => user.id}

      {:ok, %IssuedToken{raw: raw, record: record}} =
        Tokens.issue(:recovery, payload, context: "recovery")

      assert {:ok, fetched} = Tokens.fetch(:recovery, raw)
      assert fetched.id == record.id
      assert fetched.kind == "recovery"
      assert fetched.audience == "admin"
      assert fetched.subject_id == user.id
    end
  end

  defp insert_user(attrs) do
    defaults = %{username: "user-" <> Ecto.UUID.generate()}

    %User{}
    |> User.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end
end
