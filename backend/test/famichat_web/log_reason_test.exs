defmodule FamichatWeb.LogReasonTest do
  use ExUnit.Case, async: true

  alias FamichatWeb.LogReason

  test "keeps an atom reason" do
    assert LogReason.tag(:invalid) == "invalid"
  end

  test "gives only the tag and size of a tuple" do
    assert LogReason.tag({:bad_token, "secret-token-value"}) == "bad_token/2"
    assert LogReason.tag({"secret", 1}) == "tuple/2"
  end

  test "gives only the field names of a changeset" do
    changeset =
      {%{}, %{email: :string}}
      |> Ecto.Changeset.cast(%{"email" => "person@example.com"}, [:email])
      |> Ecto.Changeset.add_error(:email, "has already been taken")

    tag = LogReason.tag(changeset)

    assert tag == "invalid_changeset(email)"
    refute tag =~ "person@example.com"
  end

  test "gives only the module of a struct or exception" do
    assert LogReason.tag(%RuntimeError{message: "secret"}) == "RuntimeError"

    assert LogReason.tag(URI.parse("https://example.com/?token=secret")) ==
             "URI"
  end

  test "does not echo strings, maps or lists" do
    assert LogReason.tag("secret") == "binary"
    assert LogReason.tag(%{token: "secret"}) == "map"
    assert LogReason.tag(["secret"]) == "list"
  end
end
