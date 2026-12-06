defmodule Famichat.Chat.MessageReadBoundaryTest do
  @moduledoc """
  A harness check: a query over `messages` is written in one place,
  `Famichat.Chat.Membership.messages/2`, which keeps a reader to the messages
  from when they joined (MEM-06). Any other module that queries `Message`
  must be in the list below, with the reason it is not a person's read.
  """
  use ExUnit.Case, async: true

  # file => why its query is not a read of other people's messages
  @allowed %{
    "lib/famichat/chat/membership.ex" => "the one definition of a read",
    "lib/famichat/chat/message_service.ex" =>
      "a retry finds the sender's own message by client_message_id",
    "lib/famichat/chat/conversation_log.ex" =>
      "a retry finds the sender's own log entry by client_message_id",
    "lib/famichat/chat/attachments/blobs.ex" =>
      "a follow finds the message it follows by client_message_id, to tie blobs to it; it ties only to the same device's message and returns no content",
    "lib/famichat/chat.ex" =>
      "the read position turns a message id into its seq; no content"
  }

  @query_on_message ~r/\bin\s+(Famichat\.Chat\.)?Message\b|Repo\.\w+!?\(\s*(Famichat\.Chat\.)?Message\b/

  @tag req: "MEM-06"
  test "only the listed modules query messages" do
    found =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.filter(&(File.read!(&1) =~ @query_on_message))
      |> MapSet.new()

    assert MapSet.difference(found, MapSet.new(Map.keys(@allowed))) ==
             MapSet.new(),
           "a new query on Message: read through Membership.messages/2, " <>
             "or add the file to @allowed with the reason"

    assert MapSet.difference(MapSet.new(Map.keys(@allowed)), found) ==
             MapSet.new(),
           "a file in @allowed no longer queries Message: remove it"
  end

  @member_write ~r/ConversationMember\.changeset\(/

  @tag req: "CNV-02"
  test "only Membership writes a member row" do
    found =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.filter(&(File.read!(&1) =~ @member_write))

    assert found == ["lib/famichat/chat/membership.ex"],
           "write member rows with Membership.insert/3, not " <>
             "ConversationMember.changeset/2: #{inspect(found)}"
  end
end
